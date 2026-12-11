import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MomentsCore

/// Comprehensive tests for the three-tier adaptive reasoning capability & wire
/// engine (`AIReasoning`) and its integration with `AIService`.
final class AIReasoningTests: XCTestCase {
    override func setUp() {
        super.setUp()
        AIReasoning.clearCapabilityCacheForTesting()
        AIReasoning.clearRejectionCacheForTesting()
    }

    override func tearDown() {
        AIReasoning.clearCapabilityCacheForTesting()
        AIReasoning.clearRejectionCacheForTesting()
        super.tearDown()
    }

    private func question(maxTokens: Int = 1_000) -> AIQuestion {
        AIQuestion(
            system: "Sort it.",
            user: "Quiet café by the river.",
            schemaJSON: #"{"type":"object","properties":{"kind":{"type":"string"}},"required":["kind"]}"#,
            maxTokens: maxTokens,
            timeout: 30
        )
    }

    private func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    // MARK: - Normalization & Host Detection

    func testModelNormalizationStripsGatewayPathsVendorPrefixesAndTags() {
        XCTAssertEqual(AIReasoning.normalizeModelID("models/gemini-2.5-flash"), "gemini-2.5-flash")
        XCTAssertEqual(AIReasoning.normalizeModelID("google/gemini-2.5-pro"), "gemini-2.5-pro")
        XCTAssertEqual(AIReasoning.normalizeModelID("openrouter/anthropic/claude-3.7-sonnet"), "claude-3.7-sonnet")
        XCTAssertEqual(AIReasoning.normalizeModelID("us.anthropic.claude-3-7-sonnet-20250219-v1:0"), "claude-3-7-sonnet-20250219-v1")
        XCTAssertEqual(AIReasoning.normalizeModelID("eu.anthropic.claude-sonnet-4-5"), "claude-sonnet-4-5")
        XCTAssertEqual(AIReasoning.normalizeModelID("apac.anthropic.claude-opus-5-5"), "claude-opus-5-5")
        XCTAssertEqual(AIReasoning.normalizeModelID("global.anthropic.claude-haiku-4-5"), "claude-haiku-4-5")
        XCTAssertEqual(AIReasoning.normalizeModelID("openai.o3-mini"), "o3-mini")
        XCTAssertEqual(AIReasoning.normalizeModelID("deepseek.deepseek-r1"), "deepseek-r1")
        XCTAssertEqual(AIReasoning.normalizeModelID("qwen3:8b"), "qwen3")
        XCTAssertEqual(AIReasoning.normalizeModelID("  QWEN/Qwen3-32B:latest  "), "qwen3-32b")
        XCTAssertEqual(AIReasoning.normalizeModelID("zhipu.glm-4.5"), "glm-4.5")
        XCTAssertEqual(AIReasoning.normalizeModelID("bytedance.doubao-seed-1-6"), "doubao-seed-1-6")
    }

    func testOllamaDetection() {
        XCTAssertTrue(AIReasoning.isOllama(baseURL: "http://localhost:11434/v1"))
        XCTAssertTrue(AIReasoning.isOllama(baseURL: "http://127.0.0.1:11434/v1"))
        XCTAssertTrue(AIReasoning.isOllama(baseURL: "http://127.0.0.1:11434/api/chat"))
        XCTAssertTrue(AIReasoning.isOllama(baseURL: "https://ollama.internal.example/v1"))
        XCTAssertTrue(AIReasoning.isOllama(baseURL: "http://localhost:8080/api/show"))
        XCTAssertFalse(AIReasoning.isOllama(baseURL: "http://127.0.0.1:8080/v1"))
        XCTAssertFalse(AIReasoning.isOllama(baseURL: "https://api.openai.com/v1"))
    }

    // MARK: - Level 2: Offline Catalog Across 10+ Vendor Families

    func testNonReasoningModelsHideSelector() {
        let cases: [(String, String)] = [
            ("https://api.openai.com/v1", "gpt-4o"),
            ("https://api.openai.com/v1", "gpt-4o-mini"),
            ("https://api.openai.com/v1", "chatgpt-4o-latest"),
            ("https://api.openai.com/v1", "gpt-4.1"),
            ("https://api.openai.com/v1", "gpt-4-turbo"),
            ("https://api.openai.com/v1", "gpt-4"),
            ("https://api.openai.com/v1", "gpt-4.5-preview"),
            ("https://api.openai.com/v1", "gpt-3.5-turbo"),
            ("https://api.anthropic.com/v1", "claude-3-5-sonnet-20241022"),
            ("https://api.anthropic.com/v1", "claude-3-haiku-20240307"),
            ("https://api.anthropic.com/v1", "claude-3-opus-20240229"),
            ("https://generativelanguage.googleapis.com/v1beta/openai", "gemini-1.5-pro"),
            ("https://generativelanguage.googleapis.com/v1beta/openai", "gemini-2.0-flash"),
            ("https://api.deepseek.com/v1", "deepseek-chat"),
            ("https://api.deepseek.com/v1", "deepseek-v3"),
            ("https://api.deepseek.com/v1", "deepseek-v2.5"),
            ("https://api.deepseek.com/v1", "deepseek-coder"),
            ("https://dashscope.aliyuncs.com/compatible-mode/v1", "qwen-plus"),
            ("https://dashscope.aliyuncs.com/compatible-mode/v1", "qwen-max"),
            ("https://dashscope.aliyuncs.com/compatible-mode/v1", "qwen-turbo"),
            ("https://dashscope.aliyuncs.com/compatible-mode/v1", "qwen2.5-72b-instruct"),
            ("https://open.bigmodel.cn/api/paas/v4", "glm-4"),
            ("https://open.bigmodel.cn/api/paas/v4", "glm-4-plus"),
            ("https://open.bigmodel.cn/api/paas/v4", "glm-3-turbo"),
            ("https://ark.cn-beijing.volces.com/api/v3", "doubao-1-5-pro-32k"),
            ("https://ark.cn-beijing.volces.com/api/v3", "doubao-1.5-lite"),
            ("https://api.x.ai/v1", "grok-2-latest"),
            ("https://api.x.ai/v1", "grok-3"),
            ("https://api.x.ai/v1", "grok-3-beta"),
            ("https://api.moonshot.cn/v1", "moonshot-v1-32k"),
            ("http://localhost:11434/v1", "llama3.1:8b"),
            ("https://openrouter.ai/api/v1", "mistralai/mistral-large"),
            ("https://openrouter.ai/api/v1", "google/gemma-2-27b"),
            ("http://localhost:11434/v1", "phi-3:mini"),
        ]
        for (url, model) in cases {
            let cap = AIReasoning.classifyModelOffline(baseURL: url, model: model)
            XCTAssertEqual(cap.category, .nonReasoning, "Expected nonReasoning for \(model)")
            XCTAssertFalse(cap.supported, "Expected unsupported for \(model)")
            XCTAssertTrue(cap.options.isEmpty, "Expected empty options for \(model)")
            XCTAssertNil(cap.recommended, "Expected nil recommended for \(model)")
        }
    }

    func testFixedReasoningModelsHideSelector() {
        let models = [
            "deepseek-reasoner",
            "deepseek/deepseek-r1:free",
            "qwq-32b",
            "glm-z1-air",
            "doubao-1-5-thinking-pro",
            "doubao-1.5-thinking",
            "doubao-thinking-pro",
            "gemini-2.0-flash-thinking-exp",
            "o1-mini",
            "o1-preview",
            "kimi-k2-thinking",
        ]
        for model in models {
            let cap = AIReasoning.classifyModelOffline(baseURL: "https://example.com/v1", model: model)
            XCTAssertEqual(cap.category, .fixedReasoning, "Expected fixedReasoning for \(model)")
            XCTAssertFalse(cap.supported, "Expected unsupported for \(model)")
            XCTAssertTrue(cap.options.isEmpty)
        }
    }

    func testPureReasoningModelsNeverOfferOffOptionAndRecommendLow() {
        let standardPure = [
            "o1",
            "o1-2024-12-17",
            "o3",
            "o3-mini",
            "o4-mini",
            "gpt-5",
            "gpt-5-mini",
            "gpt-5.1",
            "claude-opus-5-5",
            "claude-fable",
            "claude-mythos",
            "gemini-2.5-pro",
            "gemini-3-pro-preview",
            "gemini-4-pro",
            "grok-4",
            "grok-4-0709",
        ]
        for model in standardPure {
            let cap = AIReasoning.classifyModelOffline(baseURL: "https://example.com/v1", model: model)
            XCTAssertEqual(cap.category, .pureReasoning, "Expected pureReasoning for \(model)")
            XCTAssertTrue(cap.supported)
            XCTAssertEqual(cap.options, [.low, .medium, .high], "Unexpected options for \(model)")
            XCTAssertFalse(cap.options.contains(.none), "Pure reasoning model \(model) must never offer Off")
            XCTAssertEqual(cap.recommended, .low)
        }

        // xAI Grok 3 Mini only supports low and high.
        let grokMini = AIReasoning.classifyModelOffline(baseURL: "https://api.x.ai/v1", model: "grok-3-mini-fast")
        XCTAssertEqual(grokMini.category, .pureReasoning)
        XCTAssertEqual(grokMini.options, [.low, .high])
        XCTAssertEqual(grokMini.recommended, .low)
    }

    func testHybridMultiTierAndBinaryModelsRecommendOff() {
        let multiTier = [
            ("https://api.anthropic.com/v1", "claude-3-7-sonnet-20250219"),
            ("https://api.anthropic.com/v1", "claude-sonnet-4-5-20250929"),
            ("https://api.anthropic.com/v1", "claude-opus-4-6"),
            ("https://api.anthropic.com/v1", "claude-haiku-5-5"),
            ("https://api.anthropic.com/v1", "claude-sonnet-5-5"),
            ("https://generativelanguage.googleapis.com/v1beta/openai", "gemini-2.5-flash"),
            ("https://generativelanguage.googleapis.com/v1beta/openai", "gemini-3-flash"),
            ("https://generativelanguage.googleapis.com/v1beta/openai", "gemini-4-neon"),
            ("https://api.deepseek.com/v1", "deepseek-v4"),
            ("https://api.deepseek.com/v1", "deepseek-flash"),
            ("https://dashscope.aliyuncs.com/compatible-mode/v1", "qwen3-32b"),
        ]
        for (url, model) in multiTier {
            let cap = AIReasoning.classifyModelOffline(baseURL: url, model: model)
            XCTAssertEqual(cap.category, .hybrid, "Expected hybrid for \(model)")
            XCTAssertTrue(cap.supported)
            XCTAssertEqual(cap.options, [.none, .low, .medium, .high], "Unexpected options for \(model)")
            XCTAssertEqual(cap.recommended, AIReasoningEffort.none)
        }

        let binary = [
            ("https://open.bigmodel.cn/api/paas/v4", "glm-4.5"),
            ("https://open.bigmodel.cn/api/paas/v4", "glm-4-6-flash"),
            ("https://ark.cn-beijing.volces.com/api/v3", "doubao-seed-1-6-250615"),
            ("https://ark.cn-beijing.volces.com/api/v3", "doubao-seed-1.6"),
            ("http://localhost:11434/v1", "qwen3:8b"),
        ]
        for (url, model) in binary {
            let cap = AIReasoning.classifyModelOffline(baseURL: url, model: model)
            XCTAssertEqual(cap.category, .hybrid, "Expected binary hybrid for \(model)")
            XCTAssertTrue(cap.supported)
            XCTAssertEqual(cap.options, [.none, .enabled], "Expected binary Off/On for \(model)")
            XCTAssertEqual(cap.recommended, AIReasoningEffort.none)
        }
    }

    func testEmptyModelAndUnknownModelClassification() {
        // Empty model on Anthropic defaults to Claude Haiku 5.5 (hybrid).
        let anthropicEmpty = AIReasoning.classifyModelOffline(baseURL: "https://api.anthropic.com/v1", model: "")
        XCTAssertEqual(anthropicEmpty.category, .hybrid)
        XCTAssertTrue(anthropicEmpty.supported)
        XCTAssertEqual(anthropicEmpty.recommended, AIReasoningEffort.none)

        // Empty model on non-Anthropic stays hidden.
        let genericEmpty = AIReasoning.classifyModelOffline(baseURL: "https://api.openai.com/v1", model: "  ")
        XCTAssertFalse(genericEmpty.supported)
        XCTAssertTrue(genericEmpty.options.isEmpty)

        // Unknown custom model shows options, recommends Off, and omits wire effort unless user picks non-Off.
        let unknown = AIReasoning.classifyModelOffline(baseURL: "https://custom.example.com/v1", model: "my-org-model-x")
        XCTAssertEqual(unknown.category, .unknown)
        XCTAssertTrue(unknown.supported)
        XCTAssertEqual(unknown.recommended, AIReasoningEffort.none)
        XCTAssertNil(AIReasoning.wireEffort(baseURL: "https://custom.example.com/v1", model: "my-org-model-x", stored: ""))
        XCTAssertEqual(AIReasoning.wireEffort(baseURL: "https://custom.example.com/v1", model: "my-org-model-x", stored: "medium"), .medium)
    }

    // MARK: - Level 1: Native API Metadata Parsers & In-Memory Cache

    func testLevel1ParsersAndCacheOverrideOfflineCatalog() {
        // 1. Anthropic /v1/models
        let anthropicData = json([
            "data": [
                [
                    "id": "claude-custom-future",
                    "capabilities": [
                        "effort": ["supported": true, "low": ["supported": true], "high": ["supported": true]],
                        "thinking": ["supported": true, "types": ["enabled": ["supported": true]]],
                    ],
                ],
                [
                    "id": "claude-no-think",
                    "capabilities": [
                        "effort": ["supported": false],
                        "thinking": ["supported": false],
                    ],
                ],
            ],
        ])
        let anthropicCaps = AIReasoning.parseAnthropicModelsMetadata(anthropicData)
        XCTAssertEqual(anthropicCaps["claude-custom-future"]?.category, .hybrid)
        XCTAssertEqual(anthropicCaps["claude-custom-future"]?.options, [.none, .low, .high])
        XCTAssertEqual(anthropicCaps["claude-custom-future"]?.source, .apiMetadata)
        XCTAssertEqual(anthropicCaps["claude-no-think"]?.supported, false)

        // 2. OpenRouter / LiteLLM /models
        let openRouterData = json([
            "data": [
                [
                    "id": "acme/future-thinker",
                    "reasoning": ["supported_efforts": ["low", "medium", "high"]],
                    "supported_parameters": ["reasoning", "temperature"],
                ],
                [
                    "id": "acme/plain-chat",
                    "supported_parameters": ["temperature", "top_p"],
                ],
            ],
        ])
        let orCaps = AIReasoning.parseOpenRouterModelsMetadata(openRouterData)
        XCTAssertEqual(orCaps["future-thinker"]?.category, .pureReasoning)
        XCTAssertEqual(orCaps["future-thinker"]?.options, [.low, .medium, .high])
        XCTAssertEqual(orCaps["plain-chat"]?.supported, false)

        // Caching overrides unknown offline classification immediately on Frame 0.
        AIReasoning.cacheCapabilities(orCaps, baseURL: "https://openrouter.ai/api/v1")
        let cached = AIReasoning.capability(baseURL: "https://openrouter.ai/api/v1/chat/completions", model: "acme/future-thinker")
        XCTAssertEqual(cached.source, .apiMetadata)
        XCTAssertEqual(cached.category, .pureReasoning)
        XCTAssertEqual(AIReasoning.wireEffort(baseURL: "https://openrouter.ai/api/v1", model: "acme/future-thinker", stored: ""), .low)

        // 3. Google Gemini /models
        let geminiData = json([
            "models": [
                ["name": "models/gemini-next-flash", "thinking": true],
                ["name": "models/gemini-next-lite", "thinking": false],
            ],
        ])
        let geminiCaps = AIReasoning.parseGeminiModelsMetadata(geminiData)
        XCTAssertEqual(geminiCaps["gemini-next-flash"]?.category, .hybrid)
        XCTAssertEqual(geminiCaps["gemini-next-lite"]?.supported, false)

        // 4. Ollama /api/show
        let ollamaThink = AIReasoning.parseOllamaShowMetadata(json(["capabilities": ["completion", "thinking"]]), model: "custom:7b")
        XCTAssertEqual(ollamaThink?.category, .hybrid)
        XCTAssertEqual(ollamaThink?.options, [.none, .enabled])
        let ollamaPlain = AIReasoning.parseOllamaShowMetadata(json(["capabilities": ["completion", "tools"]]), model: "llama3:8b")
        XCTAssertEqual(ollamaPlain?.supported, false)
    }

    // MARK: - Level 3: Cross-Provider Wire Mapping

    func testOpenAICompatibleWireDialects() throws {
        // 1. Ollama: think: Bool
        let ollamaOff = AIEndpoint(style: .openAICompatible, url: URL(string: "http://localhost:11434/v1/chat/completions")!, apiKey: "k", model: "qwen3:8b", reasoningEffort: AIReasoningEffort.none)
        XCTAssertEqual(AIService.body(question(), for: ollamaOff)["think"] as? Bool, false)
        let ollamaOn = AIEndpoint(style: .openAICompatible, url: URL(string: "http://localhost:11434/v1/chat/completions")!, apiKey: "k", model: "qwen3:8b", reasoningEffort: .enabled)
        XCTAssertEqual(AIService.body(question(), for: ollamaOn)["think"] as? Bool, true)

        // 2. DashScope / Qwen3: enable_thinking + thinking_budget
        let qwenOff = AIEndpoint(style: .openAICompatible, url: URL(string: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions")!, apiKey: "k", model: "qwen3-32b", reasoningEffort: AIReasoningEffort.none)
        let qwenOffBody = AIService.body(question(), for: qwenOff)
        XCTAssertEqual(qwenOffBody["enable_thinking"] as? Bool, false)
        XCTAssertNil(qwenOffBody["thinking_budget"])

        let qwenHigh = AIEndpoint(style: .openAICompatible, url: URL(string: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions")!, apiKey: "k", model: "qwen3-32b", reasoningEffort: .high)
        let qwenHighBody = AIService.body(question(), for: qwenHigh)
        XCTAssertEqual(qwenHighBody["enable_thinking"] as? Bool, true)
        XCTAssertEqual(qwenHighBody["thinking_budget"] as? Int, 12_000)

        // 3. Zhipu GLM-4.5 & Doubao Seed 1.6: thinking: {type: disabled|enabled}
        let zhipuOff = AIEndpoint(style: .openAICompatible, url: URL(string: "https://open.bigmodel.cn/api/paas/v4/chat/completions")!, apiKey: "k", model: "glm-4.5", reasoningEffort: AIReasoningEffort.none)
        XCTAssertEqual((AIService.body(question(), for: zhipuOff)["thinking"] as? [String: String])?["type"], "disabled")
        let doubaoOn = AIEndpoint(style: .openAICompatible, url: URL(string: "https://ark.cn-beijing.volces.com/api/v3/chat/completions")!, apiKey: "k", model: "doubao-seed-1-6", reasoningEffort: .enabled)
        XCTAssertEqual((AIService.body(question(), for: doubaoOn)["thinking"] as? [String: String])?["type"], "enabled")

        // 4. Gemini OpenAI-compat: reasoning_effort + pureReasoning clamp
        let geminiFlashOff = AIEndpoint(style: .openAICompatible, url: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")!, apiKey: "k", model: "gemini-2.5-flash", reasoningEffort: AIReasoningEffort.none)
        XCTAssertEqual(AIService.body(question(), for: geminiFlashOff)["reasoning_effort"] as? String, "none")
        let geminiProClamped = AIEndpoint(style: .openAICompatible, url: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")!, apiKey: "k", model: "gemini-2.5-pro", reasoningEffort: AIReasoningEffort.none)
        XCTAssertEqual(AIService.body(question(), for: geminiProClamped)["reasoning_effort"] as? String, "low")

        // 5. Standard OpenAI & OpenRouter
        let o3Low = AIEndpoint(style: .openAICompatible, url: URL(string: "https://api.openai.com/v1/chat/completions")!, apiKey: "k", model: "o3", reasoningEffort: .low)
        XCTAssertEqual(AIService.body(question(), for: o3Low)["reasoning_effort"] as? String, "low")
        let orQwen = AIEndpoint(style: .openAICompatible, url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!, apiKey: "k", model: "qwen/qwen3-32b", reasoningEffort: AIReasoningEffort.none)
        XCTAssertEqual(AIService.body(question(), for: orQwen)["reasoning_effort"] as? String, "none")
        XCTAssertNil(AIService.body(question(), for: orQwen)["enable_thinking"])
    }

    func testAnthropicBudgetThinkingAndAdaptiveEffortWireMapping() throws {
        // Budget thinking (Claude 3.7 .. 4.6): .none omits thinking; .low/.high sets budget_tokens & raises max_tokens.
        let sonnetOff = AIEndpoint.anthropic(apiKey: "k", model: "claude-3-7-sonnet-20250219", reasoningEffort: AIReasoningEffort.none)
        let offBody = AIService.body(question(maxTokens: 1_000), for: sonnetOff)
        XCTAssertNil(offBody["thinking"])
        XCTAssertNil((offBody["output_config"] as? [String: Any])?["effort"])

        let sonnetHigh = AIEndpoint.anthropic(apiKey: "k", model: "claude-sonnet-4-5-20250929", reasoningEffort: .high)
        let highBody = AIService.body(question(maxTokens: 1_000), for: sonnetHigh)
        let thinking = try XCTUnwrap(highBody["thinking"] as? [String: Any])
        XCTAssertEqual(thinking["type"] as? String, "enabled")
        XCTAssertEqual(thinking["budget_tokens"] as? Int, 12_000)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(highBody["max_tokens"] as? Int), 13_000)

        // Adaptive models (Claude 5.5): .none maps to minimum valid effort "low" without invalid "none".
        let haikuOff = AIEndpoint.anthropic(apiKey: "k", model: ClaudeModel.haiku.rawValue, reasoningEffort: AIReasoningEffort.none)
        let haikuOffBody = AIService.body(question(), for: haikuOff)
        XCTAssertNil(haikuOffBody["thinking"])
        XCTAssertEqual((haikuOffBody["output_config"] as? [String: Any])?["effort"] as? String, "low")

        let opusHigh = AIEndpoint.anthropic(apiKey: "k", model: ClaudeModel.opus.rawValue, reasoningEffort: .high)
        let opusHighBody = AIService.body(question(), for: opusHigh)
        XCTAssertEqual((opusHighBody["output_config"] as? [String: Any])?["effort"] as? String, "high")
    }

    // MARK: - Level 3: `<think>` Hygiene

    func testThinkTagStrippingInOpenAIAndAnthropicResponses() throws {
        let chat = AIEndpoint(style: .openAICompatible, url: URL(string: "https://api.deepseek.com/v1/chat/completions")!, apiKey: "k", model: "deepseek-r1")
        let inlineThink = json([
            "choices": [[
                "message": [
                    "role": "assistant",
                    "content": "<think>\nLet me analyze this note carefully...\n</think>\n{\"memory\":\"Quiet afternoon.\"}",
                ],
            ]],
        ])
        XCTAssertEqual(try AIService.text(status: 200, body: inlineThink, endpoint: chat), #"{"memory":"Quiet afternoon."}"#)

        // Case-insensitive & multiple blocks.
        XCTAssertEqual(
            AIReasoning.stripThinkTags(from: "<THINK>a</THINK> hello <think>b</think>"),
            "hello"
        )
        // Normal response without <think> is untouched.
        XCTAssertEqual(AIReasoning.stripThinkTags(from: "  exact spacing  "), "  exact spacing  ")

        // OpenAI content array skips thinking/reasoning blocks.
        let arrayParts = json([
            "choices": [[
                "message": [
                    "role": "assistant",
                    "content": [
                        ["type": "reasoning", "text": "secret thoughts"],
                        ["type": "thinking", "text": "more thoughts"],
                        ["type": "text", "text": #"{"ok":true}"#],
                    ],
                ],
            ]],
        ])
        XCTAssertEqual(try AIService.text(status: 200, body: arrayParts, endpoint: chat), #"{"ok":true}"#)

        // Response containing ONLY <think>...</think> is treated as unreadable (.badAnswer).
        let onlyThink = json([
            "choices": [[
                "message": ["role": "assistant", "content": "<think>still thinking</think>"],
            ]],
        ])
        XCTAssertThrowsError(try AIService.text(status: 200, body: onlyThink, endpoint: chat)) { error in
            XCTAssertEqual((error as? AIFailure)?.kind, .badAnswer)
        }
    }

    // MARK: - Level 3: Silent HTTP 400/422 Strip-and-Retry + Rejection Cache

    func testSilent400StripAndRetryCachesRejectionForSubsequentCalls() async throws {
        let endpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://strict-gateway.example.com/v1/chat/completions")!,
            apiKey: "k",
            model: "custom-model",
            reasoningEffort: .low
        )
        var capturedBodies: [[String: Any]] = []
        let okAnswer = json(["choices": [["message": ["role": "assistant", "content": "worked"]]]])
        let reject400 = json(["error": ["message": "Unrecognized request argument supplied: reasoning_effort"]])

        // First call: attempt 1 sends reasoning_effort -> 400 -> transparently retries stripped -> 200.
        let firstReply = try await AIService.ask(question(), of: endpoint) { request in
            let parsed = try self.body(request)
            capturedBodies.append(parsed)
            if parsed["reasoning_effort"] != nil {
                return (reject400, HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: "HTTP/1.1", headerFields: [:])!)
            }
            return (okAnswer, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }
        XCTAssertEqual(firstReply, "worked")
        XCTAssertEqual(capturedBodies.count, 2)
        XCTAssertEqual(capturedBodies[0]["reasoning_effort"] as? String, "low")
        XCTAssertNil(capturedBodies[1]["reasoning_effort"])
        XCTAssertTrue(AIReasoning.isReasoningRejected(url: endpoint.url, model: endpoint.model))

        // Second call: skips reasoning_effort up front (1 round-trip only).
        let secondReply = try await AIService.ask(question(), of: endpoint) { request in
            let parsed = try self.body(request)
            capturedBodies.append(parsed)
            return (okAnswer, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }
        XCTAssertEqual(secondReply, "worked")
        XCTAssertEqual(capturedBodies.count, 3)
        XCTAssertNil(capturedBodies[2]["reasoning_effort"])
    }

    func testUnrelated400ErrorDoesNotTriggerRetry() async {
        let endpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://api.openai.com/v1/chat/completions")!,
            apiKey: "k",
            model: "o3",
            reasoningEffort: .low
        )
        var attempts = 0
        let contextTooLong = json(["error": ["message": "This model's maximum context length is 128000 tokens."]])
        do {
            _ = try await AIService.ask(question(), of: endpoint) { request in
                attempts += 1
                return (contextTooLong, HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: "HTTP/1.1", headerFields: [:])!)
            }
            XCTFail("Expected badRequest failure")
        } catch {
            XCTAssertEqual((error as? AIFailure)?.kind, .badRequest)
            XCTAssertEqual(attempts, 1, "Unrelated 400 errors must not trigger a reasoning retry")
            XCTAssertFalse(AIReasoning.isReasoningRejected(url: endpoint.url, model: endpoint.model))
        }
    }

    func test422ExtraForbiddenTriggersSilentRetry() async throws {
        let endpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://vllm.example.com/v1/chat/completions")!,
            apiKey: "k",
            model: "qwen3-32b",
            reasoningEffort: .medium
        )
        var attempts = 0
        let reject422 = json(["detail": [["type": "extra_forbidden", "loc": ["body", "enable_thinking"], "msg": "Extra inputs are not permitted"]]])
        let okAnswer = json(["choices": [["message": ["role": "assistant", "content": "ok"]]]])

        let reply = try await AIService.ask(question(), of: endpoint) { request in
            attempts += 1
            let parsed = try self.body(request)
            if parsed["enable_thinking"] != nil {
                return (reject422, HTTPURLResponse(url: request.url!, statusCode: 422, httpVersion: "HTTP/1.1", headerFields: [:])!)
            }
            return (okAnswer, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }
        XCTAssertEqual(reply, "ok")
        XCTAssertEqual(attempts, 2)
    }
}
