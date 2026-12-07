import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MomentsCore

/// The one request path to a cloud model: which service an address means,
/// how each kind of request is written, how the answer's text is read and
/// how every failure comes out. No network: a stub stands in for it.
final class AIServiceTests: XCTestCase {
    private let schema = #"{"type":"object","properties":{"kind":{"type":"string"}},"required":["kind"]}"#

    private func question(timeout: Double = 30) -> AIQuestion {
        AIQuestion(system: "Sort it.", user: "Quiet café by the river.", schemaJSON: schema, maxTokens: 1_000, timeout: timeout)
    }

    private func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    // MARK: Which service

    func testTheCustomModelNeedsAKeyAnAddressAndAModel() throws {
        guard case .failure(let noKey) = AIEndpoint.custom(address: "https://models.example.com/v1", model: "m", apiKey: nil) else { return XCTFail("No key is not set up") }
        XCTAssertEqual(noKey.kind, .notSetUp)
        guard case .failure(let blankKey) = AIEndpoint.custom(address: "https://models.example.com/v1", model: "m", apiKey: "  ") else { return XCTFail("A blank key is no key") }
        XCTAssertEqual(blankKey.kind, .notSetUp)
        guard case .failure(let noModel) = AIEndpoint.custom(address: "https://models.example.com/v1", model: " ", apiKey: "k") else { return XCTFail("No model is not set up") }
        XCTAssertEqual(noModel.kind, .notSetUp)
        guard case .failure(let noAddress) = AIEndpoint.custom(address: "", model: "m", apiKey: "k") else { return XCTFail("No address is not set up") }
        XCTAssertEqual(noAddress.kind, .notSetUp)

        let custom = try AIEndpoint.custom(address: " https://models.example.com/v1/ ", model: " some-model ", apiKey: " k ").get()
        XCTAssertEqual(custom, AIEndpoint(style: .openAICompatible, url: URL(string: "https://models.example.com/v1/chat/completions")!, apiKey: "k", model: "some-model"))

        // Anthropic's own address gets its own API, Haiku when no model is named.
        let anthropic = try AIEndpoint.custom(address: "https://api.anthropic.com/v1", model: "", apiKey: "k").get()
        XCTAssertEqual(anthropic.style, .anthropic)
        XCTAssertEqual(anthropic.url, AIService.anthropicMessagesURL)
        XCTAssertEqual(anthropic.model, ClaudeModel.haiku.rawValue)
        XCTAssertFalse(AIService.isAnthropic("https://anthropic.com.example.org/v1"))
        XCTAssertTrue(AIService.isAnthropic("https://anthropic.com/v1"))
    }

    func testChatAddress() {
        XCTAssertEqual(AIService.chatURL(from: "https://example.com/v1/")?.absoluteString, "https://example.com/v1/chat/completions")
        XCTAssertEqual(AIService.chatURL(from: "https://example.com/v1/chat/completions")?.absoluteString, "https://example.com/v1/chat/completions")
        XCTAssertNil(AIService.chatURL(from: "  "))
    }

    // MARK: Writing the request

    func testClaudeRequestUsesLowEffortSchemaAndServerFallback() throws {
        let opus = AIService.request(question(), for: .anthropic(apiKey: "k", model: ClaudeModel.opus.rawValue))
        XCTAssertEqual(opus.url, AIService.anthropicMessagesURL)
        XCTAssertEqual(opus.httpMethod, "POST")
        XCTAssertEqual(opus.timeoutInterval, 30)
        XCTAssertEqual(opus.value(forHTTPHeaderField: "x-api-key"), "k")
        XCTAssertEqual(opus.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
        XCTAssertEqual(opus.value(forHTTPHeaderField: "anthropic-beta"), "server-side-fallback-2026-07-01")
        XCTAssertNil(opus.value(forHTTPHeaderField: "Authorization"))
        let sent = try body(opus)
        XCTAssertEqual(sent["model"] as? String, "claude-opus-5-5")
        XCTAssertEqual(sent["max_tokens"] as? Int, 1_000)
        XCTAssertEqual(sent["system"] as? String, "Sort it.")
        XCTAssertEqual(sent["fallbacks"] as? String, "default")
        XCTAssertNil(sent["thinking"], "Opus 5.5 rejects disabled thinking; effort is the only control")
        let output = try XCTUnwrap(sent["output_config"] as? [String: Any])
        XCTAssertEqual(output["effort"] as? String, "low")
        let format = try XCTUnwrap(output["format"] as? [String: Any])
        XCTAssertEqual(format["type"] as? String, "json_schema")
        XCTAssertNotNil(format["schema"] as? [String: Any])

        // Haiku has no server-side fallback: no header, no parameter.
        let haiku = AIService.request(question(), for: .anthropic(apiKey: "k", model: ClaudeModel.haiku.rawValue))
        XCTAssertNil(haiku.value(forHTTPHeaderField: "anthropic-beta"))
        let haikuBody = try body(haiku)
        XCTAssertNil(haikuBody["fallbacks"])
        XCTAssertEqual((haikuBody["output_config"] as? [String: Any])?["effort"] as? String, "low")

        // A model typed by hand gets the plain request (and the schema).
        let typed = try body(AIService.request(question(), for: .anthropic(apiKey: "k", model: "claude-haiku-4-5")))
        XCTAssertNil(typed["fallbacks"])
        XCTAssertNil((typed["output_config"] as? [String: Any])?["effort"])
        XCTAssertNotNil((typed["output_config"] as? [String: Any])?["format"])

        // No schema, nothing to configure but the effort.
        var plain = question()
        plain.schemaJSON = nil
        let noSchema = try body(AIService.request(plain, for: .anthropic(apiKey: "k", model: "claude-haiku-4-5")))
        XCTAssertNil(noSchema["output_config"])
    }

    func testOpenAICompatibleRequestIsThePlainChat() throws {
        let endpoint = AIEndpoint(style: .openAICompatible, url: URL(string: "https://models.example.com/v1/chat/completions")!, apiKey: "k", model: "m")
        let request = AIService.request(question(timeout: 120), for: endpoint)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer k")
        XCTAssertNil(request.value(forHTTPHeaderField: "x-api-key"))
        XCTAssertEqual(request.timeoutInterval, 120)
        let sent = try body(request)
        XCTAssertEqual(Set(sent.keys), ["model", "messages"])
        let messages = try XCTUnwrap(sent["messages"] as? [[String: String]])
        XCTAssertEqual(messages, [["role": "system", "content": "Sort it."], ["role": "user", "content": "Quiet café by the river."]])
    }

    // MARK: Reading the answer

    func testReadsTheTextOfEachKindOfAnswer() throws {
        let anthropic = AIEndpoint.anthropic(apiKey: "k", model: ClaudeModel.opus.rawValue)
        let thought = json(["content": [["type": "thinking", "thinking": ""], ["type": "text", "text": "{\"kind\":\"trip\"}"]], "stop_reason": "end_turn"])
        XCTAssertEqual(try AIService.text(status: 200, body: thought, endpoint: anthropic), "{\"kind\":\"trip\"}")
        XCTAssertThrowsError(try AIService.text(status: 200, body: json(["content": [], "stop_reason": "refusal"]), endpoint: anthropic)) { error in
            XCTAssertEqual((error as? AIFailure)?.kind, .refused)
        }
        XCTAssertThrowsError(try AIService.text(status: 200, body: json(["content": [], "stop_reason": "end_turn"]), endpoint: anthropic)) { error in
            XCTAssertEqual((error as? AIFailure)?.kind, .badAnswer)
        }

        let chat = AIEndpoint(style: .openAICompatible, url: URL(string: "https://models.example.com/v1/chat/completions")!, apiKey: "k", model: "m")
        let answer = json(["choices": [["index": 0, "message": ["role": "assistant", "content": "Sure! The cafe sounds lovely."], "finish_reason": "stop"]]])
        XCTAssertEqual(try AIService.text(status: 200, body: answer, endpoint: chat), "Sure! The cafe sounds lovely.")
        let parts = json(["choices": [["message": ["role": "assistant", "content": [["type": "text", "text": "a"], ["type": "text", "text": "b"]]]]]])
        XCTAssertEqual(try AIService.text(status: 200, body: parts, endpoint: chat), "ab")
        let refusal = json(["choices": [["message": ["role": "assistant", "content": NSNull(), "refusal": "I can't help with that."]]]])
        XCTAssertThrowsError(try AIService.text(status: 200, body: refusal, endpoint: chat)) { error in
            XCTAssertEqual((error as? AIFailure)?.kind, .refused)
        }
        let filtered = json(["choices": [["message": ["role": "assistant", "content": ""], "finish_reason": "content_filter"]]])
        XCTAssertThrowsError(try AIService.text(status: 200, body: filtered, endpoint: chat)) { error in
            XCTAssertEqual((error as? AIFailure)?.kind, .refused)
        }
        // A web page where the service should be: its title says what it is.
        let page = Data("<html><head><title>Sign in to the network</title></head><body>…</body></html>".utf8)
        XCTAssertThrowsError(try AIService.text(status: 200, body: page, endpoint: chat)) { error in
            XCTAssertEqual((error as? AIFailure)?.kind, .badAnswer)
            XCTAssertEqual((error as? AIFailure)?.status, 200)
            XCTAssertEqual((error as? AIFailure)?.detail, "No text in the answer: “Sign in to the network”")
        }
        // DeepSeek sends blank lines while a busy question waits its turn,
        // and nothing else when it closes one it never started.
        XCTAssertThrowsError(try AIService.text(status: 200, body: Data("\n\n\n\n".utf8), endpoint: chat)) { error in
            XCTAssertEqual((error as? AIFailure)?.kind, .overloaded)
        }
        var waited = Data("\n\n\n".utf8)
        waited.append(answer)
        XCTAssertEqual(try AIService.text(status: 200, body: waited, endpoint: chat), "Sure! The cafe sounds lovely.")
        // A gateway that answers an error with 200.
        let quota = json(["error": ["message": "You exceeded your current quota.", "type": "insufficient_quota"]])
        XCTAssertThrowsError(try AIService.text(status: 200, body: quota, endpoint: chat)) { error in
            XCTAssertEqual((error as? AIFailure)?.kind, .quotaUsedUp)
        }
        let paced = json(["error": ["message": "Rate limit reached", "type": "requests", "code": "rate_limit_exceeded"]])
        XCTAssertThrowsError(try AIService.text(status: 200, body: paced, endpoint: chat)) { error in
            XCTAssertEqual((error as? AIFailure)?.kind, .rateLimited)
        }
        let key = json(["error": ["message": "Invalid API key"]])
        XCTAssertThrowsError(try AIService.text(status: 200, body: key, endpoint: chat)) { error in
            XCTAssertEqual((error as? AIFailure)?.kind, .badKey)
        }
        // A failure status names the model asked for.
        XCTAssertThrowsError(try AIService.text(status: 404, body: json(["error": ["message": "The model `m` does not exist"]]), endpoint: chat)) { error in
            XCTAssertEqual(error as? AIFailure, AIFailure(.modelNotFound, status: 404, model: "m", detail: "The model `m` does not exist"))
        }
    }

    // MARK: Asking

    func testAskSendsOnceAndTurnsEveryFailureIntoAFailure() async throws {
        let endpoint = AIEndpoint(style: .openAICompatible, url: URL(string: "https://models.example.com/v1/chat/completions")!, apiKey: "k", model: "m")
        func respond(_ status: Int, _ data: Data, headers: [String: String] = [:]) -> (URLRequest) async throws -> (Data, URLResponse) {
            { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
                return (data, response)
            }
        }
        func failure(_ send: (URLRequest) async throws -> (Data, URLResponse)) async -> AIFailure? {
            do {
                _ = try await AIService.ask(question(timeout: 30), of: endpoint, send: send)
                return nil
            } catch {
                return error as? AIFailure
            }
        }

        var sent: [URLRequest] = []
        let answer = json(["choices": [["message": ["role": "assistant", "content": "ok"]]]])
        let text = try await AIService.ask(question(), of: endpoint) { request in
            sent.append(request)
            return try await respond(200, answer)(request)
        }
        XCTAssertEqual(text, "ok")
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.url, endpoint.url)

        let limited = await failure(respond(429, json(["error": ["message": "Rate limit reached", "code": "rate_limit_exceeded"]]), headers: ["Retry-After": "20"]))
        XCTAssertEqual(limited?.kind, .rateLimited)
        XCTAssertEqual(limited?.retryAfter, 20)
        XCTAssertEqual(limited?.model, "m")
        let refused = await failure(respond(401, Data()))
        XCTAssertEqual(refused?.kind, .badKey)
        let offline = await failure { _ in throw URLError(.notConnectedToInternet) }
        XCTAssertEqual(offline?.kind, .offline)
        let slow = await failure { _ in throw URLError(.timedOut) }
        XCTAssertEqual(slow?.kind, .timedOut)
        // How long it really waited, not the question's limit: a busy
        // service's blank lines can hold a question past it.
        XCTAssertEqual(slow?.waited, 0)
        let insecure = await failure { _ in throw NSError(domain: NSURLErrorDomain, code: -1022) }
        XCTAssertEqual(insecure?.kind, .insecureAddress)
        let nobody = await failure { _ in throw URLError(.cannotConnectToHost) }
        XCTAssertEqual(nobody?.kind, .cannotConnect)

        // Cancelling is not a failure to report.
        do {
            _ = try await AIService.ask(question(), of: endpoint) { _ in throw URLError(.cancelled) }
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testARequestWrittenElsewhereIsSentAsIsAndReadTheSameWay() async throws {
        // A question with pictures (a chapter's cover) writes its own body.
        let endpoint = AIEndpoint.anthropic(apiKey: "k", model: ClaudeModel.haiku.rawValue)
        var written = URLRequest(url: endpoint.url)
        written.httpMethod = "POST"
        written.httpBody = Data(#"{"pictures":2}"#.utf8)
        var sent: [URLRequest] = []
        let answer = json(["content": [["type": "text", "text": "{\"photo\":2}"]], "stop_reason": "end_turn"])
        let text = try await AIService.answer(to: written, of: endpoint) { (request: URLRequest) async throws -> (Data, URLResponse) in
            sent.append(request)
            return (answer, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }
        XCTAssertEqual(text, #"{"photo":2}"#)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.httpBody, written.httpBody)

        func failure(status: Int, _ body: Data) async -> AIFailure? {
            do {
                _ = try await AIService.answer(to: written, of: endpoint) { (request: URLRequest) async throws -> (Data, URLResponse) in
                    (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!)
                }
                return nil
            } catch {
                return error as? AIFailure
            }
        }
        let tooBig = await failure(status: 413, json(["type": "error", "error": ["type": "request_too_large", "message": "Request exceeds the maximum allowed number of bytes."]]))
        XCTAssertEqual(tooBig?.kind, .badRequest)
        XCTAssertEqual(tooBig?.model, ClaudeModel.haiku.rawValue)
        let declined = await failure(status: 200, json(["content": [], "stop_reason": "refusal"]))
        XCTAssertEqual(declined?.kind, .refused)
    }
}
