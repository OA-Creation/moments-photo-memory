// high-risk: outbound privacy boundary for single-item cloud AI translation prompts
import Foundation

/// Builds a strict, low-temperature literal translation prompt for single-item
/// user-initiated cloud AI refinement ("Refine with my AI").
///
/// Privacy boundary (owner decision, 2026-12-15; pinned by
/// `TranslationPromptTests.testThePromptSendsOnlyTheListedFacts`):
/// ONLY five text facts may ever leave the device:
/// 1. Original text (`request.text`)
/// 2. Addressing language / role (`context.authorRoleDescription`)
/// 3. Nearby replies on the same photo (`context.surroundingComments`)
/// 4. Coarse place name (`context.coarsePlaceName`, never exact GPS coordinates)
/// 5. Do-not-translate terms actually matched inside `request.text` (never the
///    full library people list)
///
/// Never photos, videos, EXIF, exact GPS coordinates, file names or paths,
/// face embeddings or crops, full people lists, or Keychain contents.
public struct AITranslationPrompt: Equatable, Sendable {
    /// Low temperature keeps cloud translation faithful and prevents creative
    /// paraphrasing or embellishment.
    public static let defaultTemperature: Double = 0.1
    /// Seconds to wait for a single-item translation response.
    public static let defaultTimeout: Double = 30
    /// Upper bound on nearby replies included as conversational context.
    public static let maxSurroundingComments: Int = 4
    /// Maximum character length kept for each nearby reply line.
    public static let maxSurroundingCommentLength: Int = 240
    /// Maximum character length kept for the addressing description.
    public static let maxAddressingLength: Int = 120
    /// Maximum character length kept for the coarse place name.
    public static let maxPlaceLength: Int = 120

    public let system: String
    public let user: String
    public let sourceLanguage: TranslationLanguage
    public let targetLanguage: TranslationLanguage
    public let matchedProtectedTerms: [String]
    public let temperature: Double
    public let maxTokens: Int
    public let timeout: Double

    public init(
        system: String,
        user: String,
        sourceLanguage: TranslationLanguage,
        targetLanguage: TranslationLanguage,
        matchedProtectedTerms: [String],
        temperature: Double = AITranslationPrompt.defaultTemperature,
        maxTokens: Int,
        timeout: Double = AITranslationPrompt.defaultTimeout
    ) {
        self.system = system
        self.user = user
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.matchedProtectedTerms = matchedProtectedTerms
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.timeout = timeout
    }

    /// Text-only `AIQuestion` ready for `AIService.ask(_:of:temperature:send:)`.
    public var question: AIQuestion {
        AIQuestion(
            system: system,
            user: user,
            schemaJSON: nil,
            maxTokens: maxTokens,
            timeout: timeout
        )
    }

    /// Constructs the bounded translation prompt for a single `TranslationRequest`.
    ///
    /// Even if a caller passes a full-library `TranslationGlossary` or extra
    /// terms in `context.matchedProtectedTerms`, only terms that actually occur
    /// in `request.text` enter the outbound prompt. GPS coordinate strings and
    /// filesystem paths passed as `coarsePlaceName` are stripped.
    public static func make(
        for request: TranslationRequest,
        timeout: Double = AITranslationPrompt.defaultTimeout
    ) -> AITranslationPrompt {
        let sourceName = languageDisplayName(for: request.sourceLanguage)
        let targetName = languageDisplayName(for: request.targetLanguage)

        let matchedTerms = resolveMatchedTerms(for: request)
        let addressing = request.context?.authorRoleDescription.flatMap(sanitizeAddressing)
        let coarsePlace = request.context?.coarsePlaceName.flatMap {
            sanitizeCoarsePlaceName(
                $0,
                privatePlaceAliases: request.glossary.privatePlaceAliases,
                matchedTerms: matchedTerms
            )
        }
        let surrounding = sanitizeSurroundingComments(request.context?.surroundingComments ?? [])

        let system = """
        You translate personal photo memories and short replies between two people from \(sourceName) (\(request.sourceLanguage.canonicalCode)) into \(targetName) (\(request.targetLanguage.canonicalCode)).
        Follow every rule strictly:
        - Translate the text under "Original text:" faithfully and completely sentence by sentence.
        - Never summarize, shorten, omit facts, merge separate ideas, embellish the wording, or invent details that are not in the original text.
        - Preserve the exact paragraph structure, line breaks, tone, punctuation style, emojis, and URLs.
        - Keep every term listed under "Keep unchanged:" verbatim without translating or transliterating it.
        - Translate well-known cities, regions, and public landmarks naturally into \(targetName) unless they appear under "Keep unchanged:".
        - Use Addressing, Place, and Surrounding replies only to resolve pronouns, register, and short replies; never translate or repeat those context lines.
        - Output ONLY the translated text itself with no preamble, no notes, no surrounding quotation marks, and no label such as "Translation:" or "译文：".
        """

        var lines: [String] = [
            "Source language: \(sourceName) (\(request.sourceLanguage.canonicalCode))",
            "Target language: \(targetName) (\(request.targetLanguage.canonicalCode))",
        ]
        if let addressing {
            lines.append("Addressing: \(addressing)")
        }
        if let coarsePlace {
            lines.append("Place: \(coarsePlace)")
        }
        if !matchedTerms.isEmpty {
            lines.append("Keep unchanged: \(matchedTerms.joined(separator: ", "))")
        }
        if !surrounding.isEmpty {
            lines.append("Surrounding replies on the same photo (context only, do not translate):")
            for comment in surrounding {
                lines.append("- \(comment)")
            }
        }
        lines.append("")
        lines.append("Original text:")
        lines.append(request.text)

        let estimatedTokens = min(4_096, max(512, request.text.count * 4))
        return AITranslationPrompt(
            system: system,
            user: lines.joined(separator: "\n"),
            sourceLanguage: request.sourceLanguage,
            targetLanguage: request.targetLanguage,
            matchedProtectedTerms: matchedTerms,
            temperature: defaultTemperature,
            maxTokens: estimatedTokens,
            timeout: timeout
        )
    }

    /// Computes the deduplicated list of protected terms that genuinely appear
    /// inside `request.text`, preventing any unmentioned library person name
    /// from ever leaving the device.
    public static func resolveMatchedTerms(for request: TranslationRequest) -> [String] {
        let protectedFromGlossary = GlossaryProtector.protect(
            request.text,
            glossary: request.glossary,
            sourceLanguage: request.sourceLanguage,
            targetLanguage: request.targetLanguage
        )
        var seen: Set<String> = []
        var result: [String] = []

        for term in protectedFromGlossary.matchedGlossaryTerms {
            let clean = singleLine(term)
            guard !clean.isEmpty, !looksLikeSensitiveArtifact(clean) else { continue }
            if seen.insert(clean.lowercased()).inserted {
                result.append(clean)
            }
        }

        if let contextTerms = request.context?.matchedProtectedTerms, !contextTerms.isEmpty {
            let contextGlossary = TranslationGlossary(personNames: contextTerms)
            let verifiedContext = GlossaryProtector.protect(
                request.text,
                glossary: contextGlossary,
                sourceLanguage: request.sourceLanguage,
                targetLanguage: request.targetLanguage
            )
            for term in verifiedContext.matchedGlossaryTerms {
                let clean = singleLine(term)
                guard !clean.isEmpty, !looksLikeSensitiveArtifact(clean) else { continue }
                if seen.insert(clean.lowercased()).inserted {
                    result.append(clean)
                }
            }
        }

        return result
    }

    /// Human-readable English language name for system and user prompt headers.
    public static func languageDisplayName(for language: TranslationLanguage) -> String {
        switch language {
        case .chineseSimplified: return "Chinese (Simplified)"
        case .chineseTraditional: return "Chinese (Traditional)"
        case .german: return "German"
        case .english: return "English"
        case .englishUK: return "English (UK)"
        case .french: return "French"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .spanish: return "Spanish"
        case .italian: return "Italian"
        case .portuguese: return "Portuguese"
        case .dutch: return "Dutch"
        case .polish: return "Polish"
        case .russian: return "Russian"
        case .ukrainian: return "Ukrainian"
        case .arabic: return "Arabic"
        case .hindi: return "Hindi"
        case .indonesian: return "Indonesian"
        case .thai: return "Thai"
        case .turkish: return "Turkish"
        case .vietnamese: return "Vietnamese"
        default: return language.canonicalCode
        }
    }

    // MARK: - Privacy Sanitizers

    private static func sanitizeAddressing(_ raw: String) -> String? {
        let clean = singleLine(raw)
        guard !clean.isEmpty, !looksLikeSensitiveArtifact(clean) else { return nil }
        return truncated(clean, limit: maxAddressingLength)
    }

    private static func sanitizeCoarsePlaceName(
        _ raw: String,
        privatePlaceAliases: [String],
        matchedTerms: [String]
    ) -> String? {
        let clean = singleLine(raw)
        guard !clean.isEmpty,
              !looksLikeGPSCoordinates(clean),
              !looksLikeStreetAddress(clean),
              !looksLikeSensitiveArtifact(clean)
        else {
            return nil
        }
        // Never leak a private place alias (such as Home / Work) via `Place:`
        // unless that term already appears in `request.text` (matchedTerms).
        let matchedLower = Set(matchedTerms.map { $0.lowercased() })
        let unmentionedAliases = privatePlaceAliases.filter { !matchedLower.contains($0.lowercased()) }
        if !unmentionedAliases.isEmpty {
            let aliasGlossary = TranslationGlossary(privatePlaceAliases: unmentionedAliases)
            let aliasHits = GlossaryProtector.findProtectedSpans(in: clean, glossary: aliasGlossary)
                .filter { $0.kind == .privatePlaceAlias }
            if !aliasHits.isEmpty {
                return nil
            }
        }
        return truncated(clean, limit: maxPlaceLength)
    }

    private static func sanitizeSurroundingComments(_ raw: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(min(raw.count, maxSurroundingComments))
        for item in raw {
            let clean = singleLine(item)
            guard !clean.isEmpty else { continue }
            result.append(truncated(clean, limit: maxSurroundingCommentLength))
            if result.count >= maxSurroundingComments {
                break
            }
        }
        return result
    }

    private static func singleLine(_ text: String) -> String {
        let filtered = String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
            if scalar == "\n" || scalar == "\r" || scalar == "\t" { return true }
            let category = scalar.properties.generalCategory
            return category != .control && category != .format
        }))
        return filtered
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
    }

    private static func truncated(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit - 1)) + "…"
    }

    /// Rejects exact GPS coordinates across common formats:
    /// - decimal pairs (`"48.1351, 11.5820"`, `"48.1351，11.5820"`, `"Near 48.1351, 11.5820."`)
    /// - decimal degrees with `°` or hemisphere markers (`"48.1351° N, 11.5820° E"`,
    ///   `"48.1351N 11.5820E"`, `"N48.1351 E11.5820"`, `"北纬48.1351° 东经11.5820°"`)
    /// - DMS (`"48°08'06\"N 11°34'55\"E"`)
    /// - key-value / URI forms (`"lat: 48.1351, lon: 11.5820"`, `"geo:48.1351,11.5820?z=15"`,
    ///   `"https://maps.google.com/?q=48.1351,11.5820"`)
    static func looksLikeGPSCoordinates(_ text: String) -> Bool {
        let patterns = [
            // Plain or hemisphere-suffixed decimal lat/lon pairs (including ASCII/full-width comma and URL query boundaries)
            #"(?:^|[\s(,:;=?，])[-+]?\d{1,3}\.\d{2,}\s*(?:°\s*)?[NSEW]?\s*[,/;\s，]\s*[-+]?\d{1,3}\.\d{2,}\s*(?:°\s*)?[NSEW]?(?:$|[\s),;.?&，])"#,
            // Prefixed hemisphere decimal pairs (e.g. "N48.1351 E11.5820" or "N 48.1351, E 11.5820")
            #"(?:^|[\s(,:;=?，])[NS]\s*\d{1,3}\.\d{2,}\s*°?\s*[,/;\s，]\s*[EW]\s*\d{1,3}\.\d{2,}\s*°?(?:$|[\s),;.?&，])"#,
            // Chinese hemisphere notation (e.g. "北纬48.1351° 东经11.5820°")
            #"(?:北纬|南纬|东经|西经)\s*\d{1,3}(?:\.\d+)?\s*°?"#,
            // Degrees-minutes-seconds (e.g. "48°08'06\"N")
            #"\d{1,3}\s*°\s*\d{1,2}\s*[′']"#,
            // Explicit lat/lon key-value or geo: URI
            #"\b(?:lat|latitude)\s*[:=]\s*[-+]?\d{1,3}\.\d+"#,
            #"\bgeo:\s*[-+]?\d{1,3}\.\d+"#,
        ]
        return patterns.contains { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// Rejects street-level / house-number addresses across German, English,
    /// and Chinese so `Place:` stays strictly at coarse city/region/landmark
    /// granularity.
    static func looksLikeStreetAddress(_ text: String) -> Bool {
        let patterns = [
            // German street/square + house number (e.g. "Maximilianstraße 17, 80539 München", "Friedrichstr. 42, Berlin")
            #"(?:straße|strasse|str\.|allee|platz|gasse|weg|ring|damm|ufer|chaussee)\s+\d+[a-z]?\b"#,
            // English leading house number + street suffix (e.g. "123 Main St, Apt 4B", "10 Downing Street, London")
            #"(?:^|,\s*)\d+[a-z]?\s+[^,\n]*\b(?:st|street|ave|avenue|rd|road|blvd|boulevard|ln|lane|dr|drive|way|ct|court|ter|terrace)\b\.?"#,
            // Apartment / suite / unit / floor number
            #"\b(?:apt|apartment|suite|ste|unit|floor|fl|room|rm|bldg|building)\s*\.?\s*#?\d+[a-z]?\b"#,
            // Chinese road/street + house/building/room number (e.g. "建国路88号3号楼", "南京西路1266号")
            #"(?:路|街|巷|道|弄|大街|胡同|里|村|园)[^\n,，]*\d+\s*(?:号|弄|栋|幢|单元|室|层|楼)"#,
            #"\d+\s*(?:号楼|号院|单元|室)"#,
        ]
        return patterns.contains { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// Rejects filesystem paths (Unix, Windows, UNC, `file://`), camera media
    /// filenames/DCIM paths, data URIs, and API key shapes (case-insensitively,
    /// aligned with `AIFailure.swift`) so they can never slip in via metadata.
    private static func looksLikeSensitiveArtifact(_ text: String) -> Bool {
        let patterns = [
            #"(?:file://|~/|(?<![\w.\-])/(?:Users|Volumes|private|var|tmp|Library|System|Applications|home|root|mnt|media|opt|etc|srv|data|run|net|Network|cores|usr)/|\b[A-Za-z]:[\\/]|\\\\[A-Za-z0-9])"#,
            #"(?:^|[\s/\\])(?:DCIM[/\\]|(?:IMG|DSC|PXL|MVIMG|VID|MOV)_[0-9A-Za-z_-]+\.(?:heic|heif|jpe?g|png|dng|raw|mov|mp4|webp)\b)"#,
            #"data:(?:image|audio|video)/"#,
            #"\b(?:sk-[A-Za-z0-9_*\-]{3,}|AIza[A-Za-z0-9_\-]{10,}|(?:tp-|bce-v3/)[A-Za-z0-9_*/\-]{6,})"#,
        ]
        return patterns.contains { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }
}
