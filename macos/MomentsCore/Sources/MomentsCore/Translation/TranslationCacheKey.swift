import Foundation

/// Distinguishes ordinary text from a voice transcript in local translation
/// lookup and cache keys. Transcript identity keeps approval per voice item.
public enum TranslationSourceKind: Hashable, Sendable, Codable {
    case text
    case voiceTranscript(id: String)

    public var cacheIdentifier: String {
        switch self {
        case .text: "text"
        case .voiceTranscript(let id): "voice-transcript:\(id)"
        }
    }

    public init?(cacheIdentifier: String) {
        if cacheIdentifier == "text" {
            self = .text
        } else if cacheIdentifier.hasPrefix("voice-transcript:") {
            self = .voiceTranscript(id: String(cacheIdentifier.dropFirst("voice-transcript:".count)))
        } else {
            return nil
        }
    }
}

/// Identifies which translation engine tier produced a cached translation so
/// higher-fidelity or cloud AI translations never collide with baseline NMT
/// entries in the local cache.
public enum TranslationEngineTier: Equatable, Hashable, Sendable, Codable {
    /// Apple on-device NMT (`.lowLatency` on 26.4+, default on macOS 15–26.3).
    case appleLowLatency
    /// Apple on-device high-fidelity translation (`.highFidelity` on 26.4+).
    case appleHighFidelity
    /// User's configured cloud AI model (single-item refine).
    case cloudAI(modelID: String)

    /// Stable identifier serialized into cache keys and disk storage.
    public var cacheIdentifier: String {
        switch self {
        case .appleLowLatency:
            return "apple-low-latency"
        case .appleHighFidelity:
            return "apple-high-fidelity"
        case .cloudAI(let modelID):
            let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return trimmed.isEmpty ? "cloud-ai" : "cloud-ai:\(trimmed)"
        }
    }

    /// Whether this engine runs completely on-device without network access.
    public var isOnDevice: Bool {
        switch self {
        case .appleLowLatency, .appleHighFidelity:
            return true
        case .cloudAI:
            return false
        }
    }

    /// Returns a canonicalized copy (trimming and lowercasing `cloudAI` model IDs)
    /// so equality, hashing, serialization, and `storageKey` always agree.
    public var normalized: TranslationEngineTier {
        switch self {
        case .appleLowLatency:
            return .appleLowLatency
        case .appleHighFidelity:
            return .appleHighFidelity
        case .cloudAI(let modelID):
            return .cloudAI(modelID: modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
    }

    public static func == (lhs: TranslationEngineTier, rhs: TranslationEngineTier) -> Bool {
        lhs.cacheIdentifier == rhs.cacheIdentifier
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(cacheIdentifier)
    }
}

/// Content-addressed key for local translation cache entries. A typed source
/// kind separates voice transcript approval from ordinary text.
///
/// Editing the source text changes `sourceTextSHA256`, automatically causing a
/// cache miss and retranslation without any iCloud or SwiftData schema changes.
public struct TranslationCacheKey: Equatable, Hashable, Sendable, Codable {
    public static let currentFormatVersion: Int = 1

    /// Lowercase hex SHA-256 of the source text and, for transcripts, their item identity.
    public let sourceTextSHA256: String
    /// Typed boundary preventing voice transcripts from colliding with text.
    public let sourceKind: TranslationSourceKind
    /// Viewer's normalized target language.
    public let targetLanguage: TranslationLanguage
    /// Engine tier that produced or will produce this translation.
    public let engineTier: TranslationEngineTier
    /// Fingerprint of the glossary (or matched glossary terms) protecting names.
    public let glossaryHash: String
    /// Cache key format version so future pipeline upgrades can bust stale entries.
    public let formatVersion: Int

    /// Creates a cache key by hashing `sourceText` (UTF-8) with SHA-256 and
    /// taking `glossary.fingerprint`.
    public init(
        sourceText: String,
        targetLanguage: TranslationLanguage,
        engineTier: TranslationEngineTier,
        glossary: TranslationGlossary = .empty,
        sourceKind: TranslationSourceKind = .text,
        formatVersion: Int = TranslationCacheKey.currentFormatVersion
    ) {
        self.init(
            sourceTextSHA256: Self.hashText(sourceText, sourceKind: sourceKind),
            targetLanguage: targetLanguage,
            engineTier: engineTier,
            glossaryHash: glossary.fingerprint,
            sourceKind: sourceKind,
            formatVersion: formatVersion
        )
    }

    /// Creates a cache key from a precomputed source hash and glossary hash.
    public init(
        sourceTextSHA256: String,
        targetLanguage: TranslationLanguage,
        engineTier: TranslationEngineTier,
        glossaryHash: String = "none",
        sourceKind: TranslationSourceKind = .text,
        formatVersion: Int = TranslationCacheKey.currentFormatVersion
    ) {
        self.sourceTextSHA256 = sourceTextSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.sourceKind = sourceKind
        self.targetLanguage = targetLanguage
        self.engineTier = engineTier.normalized
        let trimmedGlossary = glossaryHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.glossaryHash = trimmedGlossary.isEmpty ? "none" : trimmedGlossary
        self.formatVersion = formatVersion
    }

    private enum CodingKeys: String, CodingKey {
        case sourceTextSHA256
        case targetLanguage
        case engineTier
        case glossaryHash
        case sourceKind
        case formatVersion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let sourceTextSHA256 = try container.decode(String.self, forKey: .sourceTextSHA256)
        let targetLanguage = try container.decode(TranslationLanguage.self, forKey: .targetLanguage)
        let engineTier = try container.decode(TranslationEngineTier.self, forKey: .engineTier)
        let glossaryHash = try container.decodeIfPresent(String.self, forKey: .glossaryHash) ?? "none"
        let sourceKind = try container.decodeIfPresent(TranslationSourceKind.self, forKey: .sourceKind) ?? .text
        let formatVersion = try container.decodeIfPresent(Int.self, forKey: .formatVersion) ?? Self.currentFormatVersion
        self.init(
            sourceTextSHA256: sourceTextSHA256,
            targetLanguage: targetLanguage,
            engineTier: engineTier,
            glossaryHash: glossaryHash,
            sourceKind: sourceKind,
            formatVersion: formatVersion
        )
    }

    /// Canonical representation. Ordinary text retains its legacy spelling.
    public var canonicalRepresentation: String {
        let base = "v\(formatVersion)|\(sourceTextSHA256)|\(targetLanguage.canonicalCode)|\(engineTier.cacheIdentifier)|\(glossaryHash)"
        switch sourceKind {
        case .text:
            return base
        case .voiceTranscript(let id):
            return "\(base)|source-kind=voice-transcript:\(id.utf8.count):\(id)"
        }
    }

    /// Deterministic, filesystem-safe 64-character lowercase hex key derived from
    /// all fields of this cache key.
    public var storageKey: String {
        FilmHash.sha256Hex(Data(canonicalRepresentation.utf8))
    }

    /// Computes lowercase hex SHA-256 of `text` as UTF-8 bytes (uses CryptoKit
    /// on Apple platforms and `PlainSHA256` on Linux via `FilmHash`).
    public static func hashText(_ text: String) -> String {
        FilmHash.sha256Hex(Data(text.utf8))
    }

    /// Content hash that also isolates approval-gated voice transcripts.
    public static func hashText(_ text: String, sourceKind: TranslationSourceKind) -> String {
        switch sourceKind {
        case .text:
            return hashText(text)
        case .voiceTranscript(let id):
            return FilmHash.sha256Hex(Data("voice-transcript:\(id.utf8.count):\(id)\u{0}\(text)".utf8))
        }
    }
}
