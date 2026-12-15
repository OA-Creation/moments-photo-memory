import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MomentsCore

final class AIModelListFetcherTests: XCTestCase {
    override func tearDown() {
        AIReasoning.clearCapabilityCacheForTesting()
        super.tearDown()
    }

    func testModelsURLDerivationAcrossProviders() {
        XCTAssertEqual(
            AIModelListFetcher.modelsURL(from: "https://api.openai.com/v1")?.absoluteString,
            "https://api.openai.com/v1/models"
        )
        XCTAssertEqual(
            AIModelListFetcher.modelsURL(from: "https://api.openai.com/v1/")?.absoluteString,
            "https://api.openai.com/v1/models"
        )
        XCTAssertEqual(
            AIModelListFetcher.modelsURL(from: "https://api.openai.com/v1/chat/completions")?.absoluteString,
            "https://api.openai.com/v1/models"
        )
        XCTAssertEqual(
            AIModelListFetcher.modelsURL(from: "https://api.openai.com")?.absoluteString,
            "https://api.openai.com/v1/models"
        )
        XCTAssertEqual(
            AIModelListFetcher.modelsURL(from: "https://api.anthropic.com/v1")?.absoluteString,
            "https://api.anthropic.com/v1/models"
        )
        XCTAssertEqual(
            AIModelListFetcher.modelsURL(from: "https://api.anthropic.com")?.absoluteString,
            "https://api.anthropic.com/v1/models"
        )
        XCTAssertEqual(
            AIModelListFetcher.modelsURL(from: "https://ark.cn-beijing.volces.com/api/coding/v3")?.absoluteString,
            "https://ark.cn-beijing.volces.com/api/coding/v3/models"
        )
        XCTAssertEqual(
            AIModelListFetcher.modelsURL(from: "https://open.bigmodel.cn/api/coding/paas/v4")?.absoluteString,
            "https://open.bigmodel.cn/api/coding/paas/v4/models"
        )
        XCTAssertEqual(
            AIModelListFetcher.modelsURL(from: "https://qianfan.baidubce.com/v2/coding")?.absoluteString,
            "https://qianfan.baidubce.com/v2/coding/models"
        )
        XCTAssertEqual(
            AIModelListFetcher.modelsURL(from: "https://generativelanguage.googleapis.com/v1beta/openai")?.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/openai/models"
        )
        XCTAssertEqual(
            AIModelListFetcher.modelsURL(from: "https://coding.dashscope.aliyuncs.com/v1/models")?.absoluteString,
            "https://coding.dashscope.aliyuncs.com/v1/models"
        )
        // Loopback http:// is allowed; query/fragment are stripped cleanly.
        XCTAssertEqual(
            AIModelListFetcher.modelsURL(from: "http://127.0.0.1:8080/v1")?.absoluteString,
            "http://127.0.0.1:8080/v1/models"
        )
        XCTAssertEqual(
            AIModelListFetcher.modelsURL(from: "http://localhost:11434/v1")?.absoluteString,
            "http://localhost:11434/v1/models"
        )
        XCTAssertEqual(
            AIModelListFetcher.modelsURL(from: "https://example.com/v1?foo=bar#frag")?.absoluteString,
            "https://example.com/v1/models"
        )
        // Invalid schemes, missing host, and `/models` suffix bypasses are rejected.
        XCTAssertNil(AIModelListFetcher.modelsURL(from: ""))
        XCTAssertNil(AIModelListFetcher.modelsURL(from: "not-a-url"))
        XCTAssertNil(AIModelListFetcher.modelsURL(from: "file:///etc/models"))
        XCTAssertNil(AIModelListFetcher.modelsURL(from: "ftp://evil.com/models"))
        XCTAssertNil(AIModelListFetcher.modelsURL(from: "/v1/models"))
        // Non-loopback http:// is rejected at the package boundary.
        XCTAssertNil(AIModelListFetcher.modelsURL(from: "http://example.com/v1"))
        XCTAssertNil(AIModelListFetcher.modelsURL(from: "http://api.anthropic.com/v1"))
    }

    func testRequestRejectsNonLocalHTTPAndNonHTTPSchemes() {
        let remoteHTTP = AIModelListFetcher.request(baseURL: "http://example.com/v1", apiKey: "fake-key")
        if case .failure(let failure) = remoteHTTP {
            XCTAssertEqual(failure.kind, .insecureAddress)
        } else {
            XCTFail("Expected .insecureAddress for non-local http://")
        }

        let anthropicHTTP = AIModelListFetcher.request(baseURL: "http://api.anthropic.com/v1", apiKey: "sk-ant-test")
        if case .failure(let failure) = anthropicHTTP {
            XCTAssertEqual(failure.kind, .insecureAddress)
        } else {
            XCTFail("Expected .insecureAddress for http:// Anthropic")
        }

        let fileModels = AIModelListFetcher.request(baseURL: "file:///etc/models", apiKey: "fake-key")
        if case .failure(let failure) = fileModels {
            XCTAssertEqual(failure.kind, .notSetUp)
        } else {
            XCTFail("Expected .notSetUp for file:///etc/models")
        }
    }

    func testRequestHeadersForOpenAICompatibleAndAnthropic() throws {
        let openAIReq = try AIModelListFetcher.request(
            baseURL: "https://coding.dashscope.aliyuncs.com/v1",
            apiKey: "sk-sp-test"
        ).get()
        XCTAssertEqual(openAIReq.httpMethod, "GET")
        XCTAssertEqual(openAIReq.url?.absoluteString, "https://coding.dashscope.aliyuncs.com/v1/models")
        XCTAssertEqual(openAIReq.value(forHTTPHeaderField: "Authorization"), "Bearer sk-sp-test")

        let anthropicReq = try AIModelListFetcher.request(
            baseURL: "https://api.anthropic.com/v1",
            apiKey: "sk-ant-test"
        ).get()
        XCTAssertEqual(anthropicReq.url?.absoluteString, "https://api.anthropic.com/v1/models")
        XCTAssertEqual(anthropicReq.value(forHTTPHeaderField: "x-api-key"), "sk-ant-test")
        XCTAssertEqual(anthropicReq.value(forHTTPHeaderField: "anthropic-version"), AIService.anthropicVersion)

        let noKey = AIModelListFetcher.request(baseURL: "https://api.openai.com/v1", apiKey: "  ")
        if case .failure(let failure) = noKey {
            XCTAssertEqual(failure.kind, .notSetUp)
        } else {
            XCTFail("Expected .notSetUp without API key")
        }
    }

    func testParsesOpenAIFiltersUtilityModelsAndDeduplicates() throws {
        let payload = Data("""
        {
          "object": "list",
          "data": [
            { "id": "qwen3-coder-plus" },
            { "id": "text-embedding-v3" },
            { "id": "qwen3-max" },
            { "id": "qwen3-max" },
            { "id": "whisper-1" },
            { "id": "tts-1-hd" },
            { "id": "dall-e-3" },
            { "id": "omni-moderation-latest" },
            { "id": "bge-reranker-large" },
            { "id": "gpt-3.5-turbo-instruct" },
            { "id": "gpt-4o-realtime-preview" },
            { "id": "gpt-4o-transcribe" },
            { "id": "gpt-4o-audio-preview" },
            { "id": "gpt-4o-search-preview" },
            { "id": "glm-4.6" }
          ]
        }
        """.utf8)

        let models = try AIModelListFetcher.parseModels(data: payload, baseURL: "https://coding.dashscope.aliyuncs.com/v1")
        XCTAssertEqual(models.map(\.id), ["glm-4.6", "qwen3-coder-plus", "qwen3-max"])
    }

    func testParsesAnthropicPreservesOrderAndWarmsReasoningCache() async throws {
        let payload = Data("""
        {
          "data": [
            {
              "id": "claude-sonnet-5-5",
              "display_name": "Claude Sonnet 5.5",
              "capabilities": {
                "effort": { "supported": true, "levels": ["none", "low", "medium", "high"] },
                "thinking": { "supported": true }
              }
            },
            {
              "id": "claude-haiku-5-5",
              "display_name": "Claude Haiku 5.5",
              "capabilities": {
                "effort": { "supported": false },
                "thinking": { "supported": false }
              }
            }
          ]
        }
        """.utf8)

        let url = AIModelListFetcher.anthropicModelsURL
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let models = try await AIModelListFetcher.fetch(
            baseURL: "https://api.anthropic.com/v1",
            apiKey: "sk-ant-test"
        ) { _ in
            (payload, response)
        }

        XCTAssertEqual(models.map(\.id), ["claude-sonnet-5-5", "claude-haiku-5-5"])
        XCTAssertEqual(models.first?.displayName, "Claude Sonnet 5.5")
        XCTAssertEqual(models.first?.label, "Claude Sonnet 5.5 (claude-sonnet-5-5)")

        let cached = AIReasoning.cachedCapability(baseURL: "https://api.anthropic.com/v1", model: "claude-sonnet-5-5")
        XCTAssertEqual(cached?.source, .apiMetadata)
        XCTAssertEqual(cached?.category, .hybrid)
    }

    func testParsesGeminiAndOllamaShapes() throws {
        let geminiPayload = Data("""
        {
          "models": [
            { "name": "models/gemini-2.5-flash", "displayName": "Gemini 2.5 Flash" },
            { "name": "models/text-embedding-004", "displayName": "Embedding" }
          ]
        }
        """.utf8)
        let gemini = try AIModelListFetcher.parseModels(data: geminiPayload, baseURL: "https://generativelanguage.googleapis.com/v1beta/openai")
        XCTAssertEqual(gemini, [AIModelOption(id: "gemini-2.5-flash", displayName: "Gemini 2.5 Flash")])

        let ollamaPayload = Data("""
        {
          "models": [
            { "name": "qwen3:8b" },
            { "name": "llama3.2:latest" }
          ]
        }
        """.utf8)
        let ollama = try AIModelListFetcher.parseModels(data: ollamaPayload, baseURL: "http://localhost:11434/v1")
        XCTAssertEqual(ollama.map(\.id), ["llama3.2:latest", "qwen3:8b"])
    }

    func testFetchMapsHTTPErrorsToAIFailure() async {
        let url = URL(string: "https://coding.dashscope.aliyuncs.com/v1/models")!
        let unauthorized = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!
        do {
            _ = try await AIModelListFetcher.fetch(
                baseURL: "https://coding.dashscope.aliyuncs.com/v1",
                apiKey: "sk-sp-wrong"
            ) { _ in
                (Data(#"{"error":{"code":"InvalidApiKey","message":"Invalid API-key provided."}}"#.utf8), unauthorized)
            }
            XCTFail("Expected HTTP 401 to throw AIFailure")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .badKey)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testFetchRedactsAPIKeyInHTTP200ErrorAndBaseRespBodies() async {
        let url = URL(string: "https://ark.cn-beijing.volces.com/api/v3/models")!
        let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let customUUIDKey = "ark-uuid-secret-987654"
        do {
            _ = try await AIModelListFetcher.fetch(
                baseURL: "https://ark.cn-beijing.volces.com/api/v3",
                apiKey: customUUIDKey
            ) { _ in
                (Data(#"{"error":{"code":"AuthenticationError","message":"Invalid key \#(customUUIDKey) rejected"}}"#.utf8), ok)
            }
            XCTFail("Expected HTTP 200 error body to throw AIFailure")
        } catch let failure as AIFailure {
            XCTAssertFalse(failure.detail.contains(customUUIDKey), "API key must be redacted from HTTP 200 error detail: \(failure.detail)")
            XCTAssertTrue(failure.detail.contains("•••"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // MiniMax HTTP 200 base_resp error envelope with echoed key is also caught and redacted.
        let miniMaxURL = URL(string: "https://api.minimaxi.com/v1/models")!
        let miniMaxOK = HTTPURLResponse(url: miniMaxURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let geminiKey = "AIzaSyTestSecretKey99"
        do {
            _ = try await AIModelListFetcher.fetch(
                baseURL: "https://api.minimaxi.com/v1",
                apiKey: geminiKey
            ) { _ in
                (Data(#"{"base_resp":{"status_code":2049,"status_msg":"invalid api key \#(geminiKey)"}}"#.utf8), miniMaxOK)
            }
            XCTFail("Expected MiniMax HTTP 200 base_resp error to throw AIFailure")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .badKey)
            XCTAssertFalse(failure.detail.contains("TestSecretKey99"), "API key must be redacted from base_resp detail: \(failure.detail)")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
