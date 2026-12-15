import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MomentsCore

final class TranslationPromptTests: XCTestCase {
    override func tearDown() {
        AIReasoning.clearRejectionCacheForTesting()
        super.tearDown()
    }

    /// What single-item cloud AI translation refinement sends to the user's
    /// configured AI model, pinned to the five facts in AGENTS.md's Privacy
    /// section (owner decision, 2026-12-15):
    /// 1. Original text
    /// 2. Addressing language / role
    /// 3. Nearby replies on the same photo
    /// 4. Coarse place name (never exact GPS or street address)
    /// 5. Only the do-not-translate terms matched inside this text (never the
    ///    full library people list)
    ///
    /// A new kind of fact or field turns this red: the owner decides it first,
    /// then AGENTS.md, Settings › AI, and this list change together.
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

        // 1. Structural reflection checks: adding any new field to
        // TranslationContext, TranslationRequest, or AIQuestion fails this test
        // immediately even if optional/default-nil.
        let contextLabels = Mirror(reflecting: context).children.compactMap(\.label)
        XCTAssertEqual(
            contextLabels,
            ["authorRoleDescription", "surroundingComments", "coarsePlaceName", "matchedProtectedTerms"],
            "TranslationContext must hold only the four approved optional context fields"
        )
        let requestLabels = Mirror(reflecting: request).children.compactMap(\.label)
        XCTAssertEqual(
            requestLabels,
            ["id", "text", "sourceLanguage", "targetLanguage", "glossary", "context"],
            "TranslationRequest must not silently grow extra outbound metadata fields"
        )

        let prompt = AITranslationPrompt.make(for: request)
        let question = prompt.question
        let questionLabels = Mirror(reflecting: question).children.compactMap(\.label)
        XCTAssertEqual(
            questionLabels,
            ["system", "user", "schemaJSON", "maxTokens", "timeout"],
            "AITranslationPrompt must produce a text-only AIQuestion with no image or binary fields"
        )
        XCTAssertNil(question.schemaJSON)
        XCTAssertLessThanOrEqual(prompt.temperature, 0.2)

        // 2. System prompt invariance: `prompt.system` depends ONLY on the
        // language pair and never carries item-specific context or private data.
        let otherRequest = TranslationRequest(
            id: "mem-other",
            text: "Ein ganz anderer Satz ohne Kontext.",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )
        let otherPrompt = AITranslationPrompt.make(for: otherRequest)
        XCTAssertEqual(
            otherPrompt.system,
            prompt.system,
            "prompt.system must stay identical for the same language pair regardless of item context"
        )

        // 3. Exact-value, exact-once audit of every line in `prompt.user`.
        let expectedHeaders: [String: String] = [
            "Source language": "Source language: German (de)",
            "Target language": "Target language: Chinese (Simplified) (zh-Hans)",
            "Addressing": "Addressing: Partner writing in German, informal du",
            "Place": "Place: Munich",
            "Keep unchanged": "Keep unchanged: Lukas, 小满",
        ]
        var headerCounts: [String: Int] = [:]
        var surroundingHeaderCount = 0
        var originalHeaderCount = 0
        var surroundingLines: [String] = []
        var inOriginalText = false
        var capturedOriginalLines: [String] = []

        for line in prompt.user.components(separatedBy: "\n") {
            if inOriginalText {
                capturedOriginalLines.append(line)
                continue
            }
            if line == "Original text:" {
                originalHeaderCount += 1
                inOriginalText = true
                continue
            }
            if line.isEmpty {
                continue
            }
            if line == "Surrounding replies on the same photo (context only, do not translate):" {
                surroundingHeaderCount += 1
                continue
            }
            if surroundingHeaderCount == 1, line.hasPrefix("- ") {
                surroundingLines.append(String(line.dropFirst(2)))
                continue
            }
            if let colon = line.firstIndex(of: ":") {
                let key = String(line[..<colon])
                if let expectedLine = expectedHeaders[key] {
                    XCTAssertEqual(line, expectedLine, "Header '\(key)' carried unexpected extra text: \(line)")
                    headerCounts[key, default: 0] += 1
                    continue
                }
            }
            XCTFail("An unlisted fact line entered the outbound translation prompt: \(line)")
        }

        for key in expectedHeaders.keys {
            XCTAssertEqual(headerCounts[key], 1, "Expected header '\(key)' to appear exactly once")
        }
        XCTAssertEqual(surroundingHeaderCount, 1)
        XCTAssertEqual(originalHeaderCount, 1)
        XCTAssertEqual(surroundingLines, [
            "Hast du das Foto schon gesehen?",
            "Ja, direkt nach dem Kaffee!",
        ])
        XCTAssertEqual(capturedOriginalLines.joined(separator: "\n"), originalText)

        // 4. Only matched glossary terms appear; full library people list NEVER leaks.
        XCTAssertEqual(prompt.matchedProtectedTerms, ["Lukas", "小满"])

        // 5. Serialized HTTP JSON payload contains only expected text-only keys
        // (0 images / attachments) for both OpenAI-compatible and Anthropic.
        let openAIEndpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://models.example.invalid/v1/chat/completions")!,
            apiKey: "synthetic-test-key-never-real",
            model: "deepseek-chat",
            reasoningEffort: nil
        )
        let bodyDict = AIService.body(question, for: openAIEndpoint, temperature: prompt.temperature)
        XCTAssertEqual(Set(bodyDict.keys), ["model", "messages", "temperature"])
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
        let anthropicDict = AIService.body(question, for: anthropicEndpoint, temperature: prompt.temperature)
        XCTAssertEqual(Set(anthropicDict.keys), ["model", "max_tokens", "system", "messages", "output_config", "temperature"])
        let anthropicMessages = try XCTUnwrap(anthropicDict["messages"] as? [[String: Any]])
        for message in anthropicMessages {
            XCTAssertTrue(message["content"] is String, "Anthropic message content must be plain text, never an attachment array")
        }
        let anthropicBodyData = try JSONSerialization.data(withJSONObject: anthropicDict)
        let anthropicJSON = String(decoding: anthropicBodyData, as: UTF8.self)

        // 6. Real negative checks against values actually present in the test
        // inputs / endpoint (unmatched library people, private alias, API key).
        let forbiddenInputValues: [String] = [
            "SecretLibraryPersonOne",
            "SecretLibraryPersonTwo",
            "UnmentionedRelative",
            "SecretNicknameOnlyElsewhere",
            "SecretHomeAlias",
            "UnmatchedContextLeakPerson",
            "synthetic-test-key-never-real",
        ]
        for token in forbiddenInputValues {
            XCTAssertFalse(prompt.system.contains(token), "System prompt leaked forbidden token: \(token)")
            XCTAssertFalse(prompt.user.contains(token), "User prompt leaked forbidden token: \(token)")
            XCTAssertFalse(bodyJSON.contains(token), "OpenAI body leaked forbidden token: \(token)")
            XCTAssertFalse(anthropicJSON.contains(token), "Anthropic body leaked forbidden token: \(token)")
        }
    }

    /// Regression for review #616 Blocking 2:
    /// Rejects street-level addresses (DE/EN/ZH), GPS coordinate variants,
    /// case-insensitive paths/Windows/UNC/media filenames, API key prefixes,
    /// and unmentioned private place aliases, while allowing genuine coarse
    /// city/region/landmark names.
    func testCoarsePlaceNameRejectsStreetAddressesGPSVariantsPathsKeysAndPrivateAliases() {
        let syntheticHomePath = "/" + "Users" + "/synthetic/Photos/IMG_0001.HEIC"
        let syntheticLowercaseHomePath = "/" + "users" + "/synthetic/Photos/IMG_0001.HEIC"
        let syntheticDataURI = "DATA:" + "IMAGE/PNG;base64,AAAA"

        let rejectedPlaces: [String] = [
            // Street-level addresses (DE / EN / ZH)
            "Maximilianstraße 17, 80539 München",
            "Friedrichstr. 42, Berlin",
            "123 Main St, Apt 4B, San Francisco",
            "10 Downing Street, London",
            "北京市朝阳区建国路88号3号楼",
            "上海市静安区南京西路1266号",
            // GPS coordinate variants
            "48.1351, 11.5820",
            "35.011636,135.768149",
            "-33.8688 / 151.2093",
            "48°08'06\"N 11°34'55\"E",
            "48.1351° N, 11.5820° E",
            "48.1351°N 11.5820°E",
            "48.1351N 11.5820E",
            "N48.1351 E11.5820",
            "北纬48.1351° 东经11.5820°",
            "lat: 48.1351, lon: 11.5820",
            "48.1351，11.5820",
            "Near 48.1351, 11.5820.",
            "geo:48.1351,11.5820?z=15",
            "https://maps.google.com/?q=48.1351,11.5820",
            // Filesystem paths (case-insensitive, Windows, UNC, media filenames)
            syntheticHomePath,
            syntheticLowercaseHomePath,
            "FILE:///Volumes/Photos/trip.jpg",
            "file:///Volumes/Photos/trip.jpg",
            "C:\\Synthetic\\Photos\\pic.jpg",
            "D:/Photos/trip.heic",
            "\\\\server\\share\\photo.jpg",
            "/opt/local/photos/pic.jpg",
            "DCIM/100APPLE/IMG_1234.HEIC",
            "IMG_0001.HEIC",
            syntheticDataURI,
            // API key prefixes
            "tp-synthetic123456",
            "bce-v3/ALTAK-synthetic123456",
            // Unmentioned private place alias from glossary
            "SecretHomeAlias",
            "Near SecretHomeAlias",
        ]

        let glossary = TranslationGlossary(privatePlaceAliases: ["SecretHomeAlias"])
        for badPlace in rejectedPlaces {
            let request = TranslationRequest(
                id: "place-reject-test",
                text: "Wir waren am Nachmittag spazieren.",
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified,
                glossary: glossary,
                context: TranslationContext(coarsePlaceName: badPlace)
            )
            let prompt = AITranslationPrompt.make(for: request)
            XCTAssertFalse(prompt.user.contains("Place:"), "Rejected place '\(badPlace)' must omit the Place line")
            XCTAssertFalse(prompt.user.contains(badPlace), "Rejected place '\(badPlace)' must never appear in prompt")
        }

        // Valid coarse city / region / landmark names remain allowed.
        for validPlace in ["Munich", "Munich, Bavaria", "京都", "黑森林", "San Francisco, California"] {
            let validRequest = TranslationRequest(
                id: "place-valid-test",
                text: "Wir waren am Nachmittag spazieren.",
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified,
                glossary: glossary,
                context: TranslationContext(coarsePlaceName: validPlace)
            )
            let validPrompt = AITranslationPrompt.make(for: validRequest)
            XCTAssertTrue(validPrompt.user.contains("Place: \(validPlace)"), "Valid coarse place '\(validPlace)' should be kept")
        }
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

    /// Regression for review #616 Blocking 4:
    /// 1. On hybrid models sending BOTH reasoning-off and temperature, a 400
    ///    rejecting ONLY `temperature` must NOT trip `AIReasoning.markReasoningRejected`
    ///    or strip `enable_thinking: false` / `reasoning_effort: "none"`.
    /// 2. `temperature` rejection is cached per `(url, model)` so the second
    ///    request succeeds in 1 round-trip without re-sending `temperature`.
    /// 3. Anthropic `.pureReasoning` (`claude-opus-5-5`) skips `temperature` up
    ///    front, and `looksLikeTemperatureRejection` catches real provider wording.
    func testHybridModelTemperatureRejectionPreservesReasoningCachesTemperatureAndSkipsAnthropicPureReasoning() async throws {
        AIReasoning.clearRejectionCacheForTesting()

        let request = TranslationRequest(
            id: "temp-hybrid-test",
            text: "Der Kaffee war großartig.",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )
        let prompt = AITranslationPrompt.make(for: request)

        // 1. Anthropic pure-reasoning model (`claude-opus-5-5`) omits temperature up front.
        let opusEndpoint = AIEndpoint.anthropic(
            apiKey: "synthetic-key",
            model: ClaudeModel.opus.rawValue,
            reasoningEffort: .low
        )
        let opusBody = AIService.body(prompt.question, for: opusEndpoint, temperature: prompt.temperature)
        XCTAssertNil(opusBody["temperature"], "Anthropic pure-reasoning models must omit temperature")

        // Hybrid Anthropic model (`claude-sonnet-4-5` with reasoningEffort: .none) keeps temperature.
        let sonnetEndpoint = AIEndpoint.anthropic(
            apiKey: "synthetic-key",
            model: "claude-sonnet-4-5",
            reasoningEffort: AIReasoningEffort.none
        )
        let sonnetBody = AIService.body(prompt.question, for: sonnetEndpoint, temperature: prompt.temperature)
        XCTAssertEqual(sonnetBody["temperature"] as? Double, AITranslationPrompt.defaultTemperature)
        XCTAssertNil(sonnetBody["thinking"])

        // 2. Real provider temperature rejection phrasings.
        for message in [
            "Unsupported parameter: temperature is not supported for this model",
            "temperature may only be set to 1",
            "Only the default (1) value is supported for temperature",
            "temperature must be 1 for this model",
            "temperature cannot be modified",
        ] {
            XCTAssertTrue(AIReasoning.looksLikeTemperatureRejection(message), "Should recognize temperature rejection: \(message)")
            XCTAssertFalse(AIReasoning.looksLikeReasoningRejection(message), "Pure temperature rejection must not trigger reasoning rejection: \(message)")
        }

        // 3. Hybrid DashScope Qwen3 model with BOTH `enable_thinking: false` and `temperature: 0.1`.
        let qwenEndpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions")!,
            apiKey: "synthetic-key",
            model: "qwen3-32b",
            reasoningEffort: AIReasoningEffort.none
        )
        var firstRunBodies: [[String: Any]] = []
        let firstReply = try await AIService.ask(prompt.question, of: qwenEndpoint, temperature: prompt.temperature) { req in
            let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any])
            firstRunBodies.append(parsed)
            if firstRunBodies.count == 1 {
                let err = Data(#"{"error":{"message":"Unsupported parameter: temperature is not supported for this model"}}"#.utf8)
                let resp = HTTPURLResponse(url: req.url!, statusCode: 400, httpVersion: nil, headerFields: ["content-type": "application/json"])!
                return (err, resp)
            }
            let ok = Data(#"{"choices":[{"message":{"content":"咖啡太好喝了。"}}]}"#.utf8)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["content-type": "application/json"])!
            return (ok, resp)
        }
        XCTAssertEqual(firstReply, "咖啡太好喝了。")
        XCTAssertEqual(firstRunBodies.count, 2)
        XCTAssertEqual(firstRunBodies[0]["enable_thinking"] as? Bool, false)
        XCTAssertEqual(firstRunBodies[0]["temperature"] as? Double, AITranslationPrompt.defaultTemperature)
        // Retry stripped ONLY temperature and kept `enable_thinking: false`!
        XCTAssertEqual(firstRunBodies[1]["enable_thinking"] as? Bool, false, "Retry must keep reasoning disabled")
        XCTAssertNil(firstRunBodies[1]["temperature"], "Retry must strip rejected temperature")

        XCTAssertFalse(AIReasoning.isReasoningRejected(url: qwenEndpoint.url, model: qwenEndpoint.model), "Reasoning cache must not be poisoned by temperature rejection")
        XCTAssertTrue(AIReasoning.isTemperatureRejected(url: qwenEndpoint.url, model: qwenEndpoint.model), "Temperature rejection must be cached")

        // 4. Second request to the same `(url, model)` skips temperature on the first try (1 HTTP call only).
        var secondRunBodies: [[String: Any]] = []
        let secondReply = try await AIService.ask(prompt.question, of: qwenEndpoint, temperature: prompt.temperature) { req in
            let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any])
            secondRunBodies.append(parsed)
            let ok = Data(#"{"choices":[{"message":{"content":"咖啡太好喝了。"}}]}"#.utf8)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["content-type": "application/json"])!
            return (ok, resp)
        }
        XCTAssertEqual(secondReply, "咖啡太好喝了。")
        XCTAssertEqual(secondRunBodies.count, 1, "Cached temperature rejection must avoid a wasted 400 round-trip")
        XCTAssertNil(secondRunBodies[0]["temperature"])
        XCTAssertEqual(secondRunBodies[0]["enable_thinking"] as? Bool, false)
    }
}
