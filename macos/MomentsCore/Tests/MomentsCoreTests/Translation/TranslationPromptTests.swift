import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MomentsCore

final class TranslationPromptTests: XCTestCase {
    /// What single-item cloud AI translation refinement sends to the user's
    /// configured AI model, pinned to the five facts in AGENTS.md's Privacy
    /// section (owner decision, 2026-12-15):
    /// 1. Original text
    /// 2. Addressing language / role
    /// 3. Nearby replies on the same photo
    /// 4. Coarse place name (never exact GPS)
    /// 5. Only the do-not-translate terms matched inside this text (never the
    ///    full library people list)
    ///
    /// A new kind of fact turns this red: the owner decides it first, then
    /// AGENTS.md, Settings › AI, and this list change together.
    func testThePromptSendsOnlyTheListedFacts() throws {
        let originalParagraph1 = "Mit Lukas und 小满 in München — der Kaffee war großartig! ☕️"
        let originalParagraph2 = "Am Nachmittag sind wir noch am Fluss spazieren gegangen."
        let originalText = "\(originalParagraph1)\n\n\(originalParagraph2)"

        // Full library glossary containing BOTH matched names and unmentioned
        // library people / private places that MUST NEVER leave the device.
        let fullLibraryGlossary = TranslationGlossary(
            personNames: [
                "Lukas",
                "SecretLibraryPersonOne",
                "SecretLibraryPersonTwo",
                "UnmentionedRelative",
            ],
            nicknames: [
                "小满",
                "SecretNicknameOnlyElsewhere",
            ],
            privatePlaceAliases: [
                "SecretHomeAlias",
            ]
        )

        // Deliberately inject an unmatched name into `matchedProtectedTerms` to
        // prove `AITranslationPrompt` independently verifies every term against
        // `request.text` before sending.
        let context = TranslationContext(
            authorRoleDescription: "Partner writing in German, informal du",
            surroundingComments: [
                "Hast du das Foto schon gesehen?",
                "Ja, direkt nach dem Kaffee!",
            ],
            coarsePlaceName: "Munich",
            matchedProtectedTerms: [
                "Lukas",
                "UnmatchedContextLeakPerson",
            ]
        )

        let request = TranslationRequest(
            id: "mem-privacy-1",
            text: originalText,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified,
            glossary: fullLibraryGlossary,
            context: context
        )

        let prompt = AITranslationPrompt.make(for: request)

        // 1. Structural check on AIQuestion: text-only fields, zero binary/image slots.
        let question = prompt.question
        let questionLabels = Mirror(reflecting: question).children.compactMap(\.label)
        XCTAssertEqual(
            questionLabels,
            ["system", "user", "schemaJSON", "maxTokens", "timeout"],
            "AITranslationPrompt must produce a text-only AIQuestion with no image or binary fields"
        )
        XCTAssertNil(question.schemaJSON)
        XCTAssertLessThanOrEqual(prompt.temperature, 0.2)

        // 2. Line-by-line allowlist audit of `prompt.user`: every line must be
        // one of the five approved facts or the verbatim original text.
        let allowedHeaderPatterns: [String] = [
            #"^Source language: [A-Za-z ()]+ \([a-zA-Z-]+\)$"#,
            #"^Target language: [A-Za-z ()]+ \([a-zA-Z-]+\)$"#,
            #"^Addressing: [^\n]+$"#,
            #"^Place: [^\n]+$"#,
            #"^Keep unchanged: [^\n]+$"#,
        ]
        var seenHeaders: Set<Int> = []
        var sawSurroundingSection = false
        var surroundingLines: [String] = []
        var inOriginalText = false
        var capturedOriginalLines: [String] = []

        for line in prompt.user.components(separatedBy: "\n") {
            if inOriginalText {
                capturedOriginalLines.append(line)
                continue
            }
            if line == "Original text:" {
                inOriginalText = true
                continue
            }
            if line.isEmpty {
                continue
            }
            if line == "Surrounding replies on the same photo (context only, do not translate):" {
                sawSurroundingSection = true
                continue
            }
            if sawSurroundingSection, line.hasPrefix("- ") {
                surroundingLines.append(String(line.dropFirst(2)))
                continue
            }
            if let matchedIndex = allowedHeaderPatterns.firstIndex(where: {
                line.range(of: $0, options: .regularExpression) != nil
            }) {
                seenHeaders.insert(matchedIndex)
                continue
            }
            XCTFail("An unlisted fact line entered the outbound translation prompt: \(line)")
        }

        XCTAssertEqual(
            seenHeaders,
            Set(allowedHeaderPatterns.indices),
            "Every listed fact must appear in this test's prompt so every pattern is verified"
        )
        XCTAssertTrue(sawSurroundingSection)
        XCTAssertEqual(surroundingLines, [
            "Hast du das Foto schon gesehen?",
            "Ja, direkt nach dem Kaffee!",
        ])
        XCTAssertEqual(capturedOriginalLines.joined(separator: "\n"), originalText)

        // 3. Only matched glossary terms appear; full library people list NEVER leaks.
        XCTAssertEqual(prompt.matchedProtectedTerms, ["Lukas", "小满"])
        XCTAssertTrue(prompt.user.contains("Keep unchanged: Lukas, 小满"))

        // 4. Serialized HTTP JSON payload contains plain-text strings only (0 images).
        let openAIEndpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://models.example.invalid/v1/chat/completions")!,
            apiKey: "synthetic-test-key-never-real",
            model: "deepseek-chat",
            reasoningEffort: nil
        )
        let bodyDict = AIService.body(question, for: openAIEndpoint, temperature: prompt.temperature)
        let messages = try XCTUnwrap(bodyDict["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 2)
        for message in messages {
            XCTAssertTrue(message["content"] is String, "Outbound AI message content must be plain text, never an image/attachment array")
        }
        let bodyData = try JSONSerialization.data(withJSONObject: bodyDict)
        let bodyJSON = String(decoding: bodyData, as: UTF8.self)

        let anthropicEndpoint = AIEndpoint.anthropic(
            apiKey: "synthetic-test-key-never-real",
            model: ClaudeModel.haiku.rawValue,
            reasoningEffort: AIReasoningEffort.none
        )
        let anthropicBodyData = try JSONSerialization.data(
            withJSONObject: AIService.body(question, for: anthropicEndpoint, temperature: prompt.temperature)
        )
        let anthropicJSON = String(decoding: anthropicBodyData, as: UTF8.self)

        // 5. Forbidden tokens must NEVER appear in prompt or serialized payloads.
        let forbiddenImageKey = ["image", "url"].joined(separator: "_")
        let forbiddenMediaTypeKey = ["media", "type"].joined(separator: "_")
        let forbiddenImageBlock = "\"type\":" + "\"image\""
        let forbiddenTokens: [String] = [
            // Unmatched library people & private place aliases
            "SecretLibraryPersonOne",
            "SecretLibraryPersonTwo",
            "UnmentionedRelative",
            "SecretNicknameOnlyElsewhere",
            "SecretHomeAlias",
            "UnmatchedContextLeakPerson",
            // Image / multimodal payload fields
            forbiddenImageKey,
            forbiddenImageBlock,
            forbiddenMediaTypeKey,
            "base64",
            "JFIF",
            // Keychain / API key
            "synthetic-test-key-never-real",
            // EXIF / GPS / paths
            "48.1351",
            "11.5820",
            "/" + "Users/",
            "EXIF",
            "faceEmbedding",
        ]
        for token in forbiddenTokens {
            XCTAssertFalse(prompt.system.contains(token), "System prompt leaked forbidden token: \(token)")
            XCTAssertFalse(prompt.user.contains(token), "User prompt leaked forbidden token: \(token)")
            XCTAssertFalse(bodyJSON.contains(token), "OpenAI body leaked forbidden token: \(token)")
            XCTAssertFalse(anthropicJSON.contains(token), "Anthropic body leaked forbidden token: \(token)")
        }
    }

    func testCoarsePlaceNameRejectsGPSCoordinatesAndFilePaths() {
        let syntheticHomePath = "/" + "Users" + "/synthetic/Photos/IMG_0001.HEIC"
        let gpsSamples = [
            "48.1351, 11.5820",
            "35.011636,135.768149",
            "-33.8688 / 151.2093",
            "48°08'06\"N 11°34'55\"E",
            syntheticHomePath,
            "file:///Volumes/Photos/trip.jpg",
        ]

        for badPlace in gpsSamples {
            let request = TranslationRequest(
                id: "gps-test",
                text: "Wir waren am Nachmittag spazieren.",
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified,
                context: TranslationContext(coarsePlaceName: badPlace)
            )
            let prompt = AITranslationPrompt.make(for: request)
            XCTAssertFalse(prompt.user.contains("Place:"), "Rejected place \(badPlace) must omit the Place line")
            XCTAssertFalse(prompt.user.contains(badPlace), "Rejected place \(badPlace) must never appear in prompt")
        }

        // Normal coarse city/region names remain allowed.
        let validRequest = TranslationRequest(
            id: "city-test",
            text: "Wir waren am Nachmittag spazieren.",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified,
            context: TranslationContext(coarsePlaceName: "Munich, Bavaria")
        )
        let validPrompt = AITranslationPrompt.make(for: validRequest)
        XCTAssertTrue(validPrompt.user.contains("Place: Munich, Bavaria"))
    }

    func testEmptyOptionalContextOmitsOptionalLines() {
        let request = TranslationRequest(
            id: "minimal",
            text: "Das Wetter war heute wirklich schön.",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )
        let prompt = AITranslationPrompt.make(for: request)

        XCTAssertTrue(prompt.user.contains("Source language: German (de)"))
        XCTAssertTrue(prompt.user.contains("Target language: Chinese (Simplified) (zh-Hans)"))
        XCTAssertFalse(prompt.user.contains("Addressing:"))
        XCTAssertFalse(prompt.user.contains("Place:"))
        XCTAssertFalse(prompt.user.contains("Keep unchanged:"))
        XCTAssertFalse(prompt.user.contains("Surrounding replies"))
        XCTAssertTrue(prompt.user.hasSuffix("\n\nOriginal text:\nDas Wetter war heute wirklich schön."))
    }

    func testSurroundingCommentsAreBoundedAndCollapsedToSingleLines() {
        let longReply = String(repeating: "a", count: 300)
        let request = TranslationRequest(
            id: "bounded",
            text: "Ja, genau!",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified,
            context: TranslationContext(surroundingComments: [
                "First line\nsecond line",
                longReply,
                "Third reply",
                "Fourth reply",
                "Fifth reply should be dropped",
            ])
        )
        let prompt = AITranslationPrompt.make(for: request)

        XCTAssertTrue(prompt.user.contains("- First line second line"))
        XCTAssertTrue(prompt.user.contains("- Third reply"))
        XCTAssertTrue(prompt.user.contains("- Fourth reply"))
        XCTAssertFalse(prompt.user.contains("Fifth reply should be dropped"))
        XCTAssertFalse(prompt.user.contains(longReply))
    }

    func testLowTemperatureBodyInjectionAndUnsupportedTemperatureRetry() async throws {
        let request = TranslationRequest(
            id: "temp-test",
            text: "Der Kaffee war großartig.",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )
        let prompt = AITranslationPrompt.make(for: request)

        // 1. Standard non-reasoning / hybrid endpoints receive low temperature.
        let chatEndpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://api.deepseek.com/v1/chat/completions")!,
            apiKey: "synthetic-key",
            model: "deepseek-chat"
        )
        let chatBody = AIService.body(prompt.question, for: chatEndpoint, temperature: prompt.temperature)
        XCTAssertEqual(chatBody["temperature"] as? Double, AITranslationPrompt.defaultTemperature)

        // 2. Anthropic without legacy budget thinking receives low temperature.
        let claudeEndpoint = AIEndpoint.anthropic(
            apiKey: "synthetic-key",
            model: "claude-sonnet-4-5",
            reasoningEffort: AIReasoningEffort.none
        )
        let claudeBody = AIService.body(prompt.question, for: claudeEndpoint, temperature: prompt.temperature)
        XCTAssertEqual(claudeBody["temperature"] as? Double, AITranslationPrompt.defaultTemperature)
        XCTAssertNil(claudeBody["thinking"])

        // 3. Pure-reasoning OpenAI models omit temperature to avoid 400 errors.
        let o3Endpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://api.openai.com/v1/chat/completions")!,
            apiKey: "synthetic-key",
            model: "o3-mini",
            reasoningEffort: .low
        )
        let o3Body = AIService.body(prompt.question, for: o3Endpoint, temperature: prompt.temperature)
        XCTAssertNil(o3Body["temperature"])

        // 4. Unknown custom model that rejects `temperature` retries cleanly without it.
        let customEndpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://custom.example.invalid/v1/chat/completions")!,
            apiKey: "synthetic-key",
            model: "strict-model"
        )
        var attempts: [[String: Any]] = []
        let reply = try await AIService.ask(prompt.question, of: customEndpoint, temperature: prompt.temperature) { req in
            let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any])
            attempts.append(parsed)
            if attempts.count == 1 {
                let err = Data(#"{"error":{"message":"Unsupported parameter: temperature is not supported for this model"}}"#.utf8)
                let resp = HTTPURLResponse(url: req.url!, statusCode: 400, httpVersion: nil, headerFields: ["content-type": "application/json"])!
                return (err, resp)
            }
            let ok = Data(#"{"choices":[{"message":{"content":"咖啡太好喝了。"}}]}"#.utf8)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["content-type": "application/json"])!
            return (ok, resp)
        }
        XCTAssertEqual(reply, "咖啡太好喝了。")
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts[0]["temperature"] as? Double, AITranslationPrompt.defaultTemperature)
        XCTAssertNil(attempts[1]["temperature"])
    }
}
