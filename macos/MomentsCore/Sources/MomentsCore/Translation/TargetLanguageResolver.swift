import Foundation

/// A normalized BCP-47 language identifier used across translation rules,
/// caching, and engine protocols.
///
/// Canonical forms keep Chinese scripts explicit (`zh-Hans` / `zh-Hant`) and
/// preserve `en-GB` where Apple Translation distinguishes it, while collapsing
/// other regional variants (such as `de-DE`, `de-AT`, `fr-FR`, `en-US`) to
/// their primary subtag.
public struct TranslationLanguage: Equatable, Hashable, Sendable, Codable, CustomStringConvertible {
    /// Canonical normalized identifier (for example `"zh-Hans"`, `"zh-Hant"`,
    /// `"de"`, `"en"`, `"en-GB"`, `"fr"`).
    public let canonicalCode: String

    /// Primary ISO 639 language subtag in lowercase (for example `"zh"`,
    /// `"de"`, `"en"`).
    public let primaryCode: String

    /// Optional script subtag in title case (for example `"Hans"`, `"Hant"`).
    public let scriptCode: String?

    /// Optional preserved region subtag in uppercase (for example `"GB"`).
    public let regionCode: String?

    public var description: String { canonicalCode }

    public static let chineseSimplified = TranslationLanguage(uncheckedCanonical: "zh-Hans", primary: "zh", script: "Hans", region: nil)
    public static let chineseTraditional = TranslationLanguage(uncheckedCanonical: "zh-Hant", primary: "zh", script: "Hant", region: nil)
    public static let german = TranslationLanguage(uncheckedCanonical: "de", primary: "de", script: nil, region: nil)
    public static let english = TranslationLanguage(uncheckedCanonical: "en", primary: "en", script: nil, region: nil)
    public static let englishUK = TranslationLanguage(uncheckedCanonical: "en-GB", primary: "en", script: nil, region: "GB")
    public static let french = TranslationLanguage(uncheckedCanonical: "fr", primary: "fr", script: nil, region: nil)
    public static let japanese = TranslationLanguage(uncheckedCanonical: "ja", primary: "ja", script: nil, region: nil)
    public static let korean = TranslationLanguage(uncheckedCanonical: "ko", primary: "ko", script: nil, region: nil)
    public static let spanish = TranslationLanguage(uncheckedCanonical: "es", primary: "es", script: nil, region: nil)
    public static let italian = TranslationLanguage(uncheckedCanonical: "it", primary: "it", script: nil, region: nil)
    public static let portuguese = TranslationLanguage(uncheckedCanonical: "pt", primary: "pt", script: nil, region: nil)
    public static let dutch = TranslationLanguage(uncheckedCanonical: "nl", primary: "nl", script: nil, region: nil)
    public static let polish = TranslationLanguage(uncheckedCanonical: "pl", primary: "pl", script: nil, region: nil)
    public static let russian = TranslationLanguage(uncheckedCanonical: "ru", primary: "ru", script: nil, region: nil)
    public static let ukrainian = TranslationLanguage(uncheckedCanonical: "uk", primary: "uk", script: nil, region: nil)
    public static let arabic = TranslationLanguage(uncheckedCanonical: "ar", primary: "ar", script: nil, region: nil)
    public static let hindi = TranslationLanguage(uncheckedCanonical: "hi", primary: "hi", script: nil, region: nil)
    public static let indonesian = TranslationLanguage(uncheckedCanonical: "id", primary: "id", script: nil, region: nil)
    public static let thai = TranslationLanguage(uncheckedCanonical: "th", primary: "th", script: nil, region: nil)
    public static let turkish = TranslationLanguage(uncheckedCanonical: "tr", primary: "tr", script: nil, region: nil)
    public static let vietnamese = TranslationLanguage(uncheckedCanonical: "vi", primary: "vi", script: nil, region: nil)

    /// The 21 languages supported by Apple's on-device `Translation` framework
    /// (`ar-AE`, `de`, `en`, `en-GB`, `es`, `fr`, `hi`, `id`, `it`, `ja`, `ko`,
    /// `nl`, `pl`, `pt`, `ru`, `th`, `tr`, `uk`, `vi`, `zh`, `zh-TW`).
    public static let appleSupportedLanguages: Set<TranslationLanguage> = [
        .arabic,
        .german,
        .english,
        .englishUK,
        .spanish,
        .french,
        .hindi,
        .indonesian,
        .italian,
        .japanese,
        .korean,
        .dutch,
        .polish,
        .portuguese,
        .russian,
        .thai,
        .turkish,
        .ukrainian,
        .vietnamese,
        .chineseSimplified,
        .chineseTraditional,
    ]

    /// Creates a normalized `TranslationLanguage` from any BCP-47 or Apple
    /// locale identifier. Returns `nil` for blank strings or non-language
    /// placeholders (`"system"`, `"Base"`, `"und"`).
    public init?(identifier: String) {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Strip ICU/Locale extensions such as "@calendar=gregorian".
        let withoutExtensions = trimmed.split(separator: "@", maxSplits: 1).first.map(String.init) ?? trimmed
        let cleaned = withoutExtensions.replacingOccurrences(of: "_", with: "-")
        let parts = cleaned.split(separator: "-").map(String.init)
        guard let firstPart = parts.first else { return nil }

        let primary = firstPart.lowercased()
        if primary == "system" || primary == "base" || primary == "und" || primary == "mul" {
            return nil
        }
        guard primary.count >= 2 && primary.count <= 3,
              primary.unicodeScalars.allSatisfy({ $0.value >= 0x61 && $0.value <= 0x7A })
        else {
            return nil
        }

        let remaining = parts.dropFirst().map { $0.lowercased() }

        if primary == "zh" {
            // BCP-47: explicit script subtag (`Hans` / `Hant`) takes precedence
            // over regional subtags (`TW`, `HK`, `MO`, `CN`, `SG`).
            if remaining.contains("hans") {
                self = .chineseSimplified
            } else if remaining.contains("hant")
                || remaining.contains("tw")
                || remaining.contains("hk")
                || remaining.contains("mo")
            {
                self = .chineseTraditional
            } else {
                self = .chineseSimplified
            }
            return
        }

        if primary == "en" {
            if remaining.contains("gb") || remaining.contains("uk") {
                self = .englishUK
            } else {
                self = .english
            }
            return
        }

        // Handle legacy Indonesian code "in" -> "id" and Hebrew "iw" -> "he".
        let normalizedPrimary: String
        switch primary {
        case "in": normalizedPrimary = "id"
        case "iw": normalizedPrimary = "he"
        default: normalizedPrimary = primary
        }

        self.init(uncheckedCanonical: normalizedPrimary, primary: normalizedPrimary, script: nil, region: nil)
    }

    private init(uncheckedCanonical: String, primary: String, script: String?, region: String?) {
        self.canonicalCode = uncheckedCanonical
        self.primaryCode = primary
        self.scriptCode = script
        self.regionCode = region
    }

    public var isChinese: Bool {
        primaryCode == "zh"
    }

    /// Whether this language primarily uses the Latin alphabet.
    public var usesLatinScript: Bool {
        Self.latinPrimaryCodes.contains(primaryCode)
    }

    /// Whether this language is among the 21 languages supported by Apple's
    /// on-device `Translation` framework.
    public var isSupportedByAppleTranslation: Bool {
        Self.appleSupportedLanguages.contains(self)
    }

    /// Identifier suitable for `Locale.Language(identifier:)` with Apple's
    /// `Translation` framework.
    public var appleTranslationIdentifier: String {
        switch self {
        case .chineseSimplified: return "zh-Hans"
        case .chineseTraditional: return "zh-Hant"
        case .arabic: return "ar-AE"
        default: return canonicalCode
        }
    }

    /// Returns whether `other` represents the same language for translation
    /// skip decisions.
    ///
    /// - Parameters:
    ///   - other: The language to compare against.
    ///   - treatChineseScriptsAsSame: When `true` (default), `zh-Hans` and
    ///     `zh-Hant` are treated as the same language so Simplified/Traditional
    ///     Chinese are never translated into each other.
    public func isSameLanguage(
        as other: TranslationLanguage,
        treatChineseScriptsAsSame: Bool = true
    ) -> Bool {
        if self == other {
            return true
        }
        if primaryCode == "en" && other.primaryCode == "en" {
            return true
        }
        if treatChineseScriptsAsSame && isChinese && other.isChinese {
            return true
        }
        return false
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = TranslationLanguage(identifier: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid TranslationLanguage identifier: \(raw)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(canonicalCode)
    }

    private static let latinPrimaryCodes: Set<String> = [
        "af", "ca", "cs", "cy", "da", "de", "en", "es", "et", "eu", "fi",
        "fr", "ga", "gl", "hr", "hu", "id", "is", "it", "lt", "lv", "ms",
        "mt", "nb", "nl", "nn", "no", "pl", "pt", "ro", "sk", "sl", "sq",
        "sv", "sw", "tl", "tr", "vi",
    ]
}

/// Resolves the viewer's target translation language from the running app's
/// language setting, system preferred languages, and bundle localizations.
///
/// Product rule (2026-12-15 decision D3):
/// 1. If the user explicitly chose a per-app language in Moments, use that
///    app language.
/// 2. If the app follows the system ("Same as System") and the system's
///    preferred language is a 4th language (for example French or Traditional
///    Chinese) supported by Apple Translation, prefer that system language.
/// 3. Otherwise fall back to the app's active bundle localization, and finally
///    to English.
public enum AppTargetLanguageResolver {
    public enum ResolutionSource: Equatable, Hashable, Sendable {
        case explicitAppLanguage
        case systemPreferredLanguage
        case bundleLocalization
        case fallbackDefault
    }

    public struct Resolution: Equatable, Hashable, Sendable {
        public let language: TranslationLanguage
        public let source: ResolutionSource

        public init(language: TranslationLanguage, source: ResolutionSource) {
            self.language = language
            self.source = source
        }
    }

    /// Resolves the viewer's target language along with which tier supplied it.
    public static func resolve(
        explicitAppLanguage: String? = nil,
        systemPreferredLanguages: [String] = [],
        bundlePreferredLocalizations: [String] = [],
        supportedLanguages: Set<TranslationLanguage> = TranslationLanguage.appleSupportedLanguages
    ) -> Resolution {
        if let explicit = explicitAppLanguage,
           let parsed = TranslationLanguage(identifier: explicit)
        {
            return Resolution(language: parsed, source: .explicitAppLanguage)
        }

        if let firstSystem = firstValidLanguage(in: systemPreferredLanguages),
           supportedLanguages.contains(firstSystem)
        {
            return Resolution(language: firstSystem, source: .systemPreferredLanguage)
        }

        if let bundleLanguage = firstValidLanguage(in: bundlePreferredLocalizations) {
            return Resolution(language: bundleLanguage, source: .bundleLocalization)
        }

        return Resolution(language: .english, source: .fallbackDefault)
    }

    /// Convenience wrapper returning only the resolved `TranslationLanguage`.
    public static func resolveLanguage(
        explicitAppLanguage: String? = nil,
        systemPreferredLanguages: [String] = [],
        bundlePreferredLocalizations: [String] = [],
        supportedLanguages: Set<TranslationLanguage> = TranslationLanguage.appleSupportedLanguages
    ) -> TranslationLanguage {
        resolve(
            explicitAppLanguage: explicitAppLanguage,
            systemPreferredLanguages: systemPreferredLanguages,
            bundlePreferredLocalizations: bundlePreferredLocalizations,
            supportedLanguages: supportedLanguages
        ).language
    }

    /// Extracts an explicit per-app language identifier from the app's own
    /// `AppleLanguages` defaults array, returning `nil` when absent or unset.
    public static func extractExplicitAppLanguage(fromAppleLanguages languages: [String]?) -> String? {
        guard let languages else { return nil }
        for entry in languages {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            if TranslationLanguage(identifier: trimmed) != nil {
                return trimmed
            }
        }
        return nil
    }

    private static func firstValidLanguage(in list: [String]) -> TranslationLanguage? {
        for raw in list {
            if let parsed = TranslationLanguage(identifier: raw) {
                return parsed
            }
        }
        return nil
    }
}

public typealias TargetLanguageResolver = AppTargetLanguageResolver
