import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The Claude models the app knows by name, for the request options only they take.
public enum ClaudeModel: String, CaseIterable, Sendable {
    case haiku = "claude-haiku-5-5"
    case sonnet = "claude-sonnet-5-5"
    case opus = "claude-opus-5-5"

    /// Haiku has no server-side fallback model; a declined note stays declined.
    public var supportsServerFallback: Bool { self != .haiku }
}

/// Where an AI service is and how to talk to it.
public struct AIEndpoint: Equatable, Sendable {
    public enum Style: String, Sendable {
        /// Anthropic's Messages API.
        case anthropic
        /// The OpenAI-compatible chat API most services speak.
        case openAICompatible
    }

    public var style: Style
    public var url: URL
    public var apiKey: String
    public var model: String
    public var reasoningEffort: AIReasoningEffort?

    public init(style: Style, url: URL, apiKey: String, model: String, reasoningEffort: AIReasoningEffort? = nil) {
        self.style = style
        self.url = url
        self.apiKey = apiKey
        self.model = model
        self.reasoningEffort = reasoningEffort
    }

    /// Anthropic's own API with a key, and Haiku unless a model is named.
    public static func anthropic(apiKey: String, model: String, reasoningEffort: AIReasoningEffort? = nil) -> AIEndpoint {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return AIEndpoint(
            style: .anthropic,
            url: AIService.anthropicMessagesURL,
            apiKey: apiKey,
            model: name.isEmpty ? ClaudeModel.haiku.rawValue : name,
            reasoningEffort: reasoningEffort
        )
    }

    /// The custom model the person set up: an address, a model name and a
    /// key. Anthropic's own API when the address is Anthropic's (the model
    /// may be left empty there), the OpenAI-compatible chat API at the
    /// address otherwise. `.notSetUp` when something is missing.
    public static func custom(
        address: String,
        model: String,
        apiKey: String?,
        reasoningEffort: AIReasoningEffort? = nil
    ) -> Result<AIEndpoint, AIFailure> {
        let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty else { return .failure(AIFailure(.notSetUp, detail: "no key")) }
        let base = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if AIService.isAnthropic(base) {
            return .success(anthropic(apiKey: key, model: model, reasoningEffort: reasoningEffort))
        }
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let url = AIService.chatURL(from: base) else {
            return .failure(AIFailure(.notSetUp, detail: name.isEmpty ? "no model" : "no address"))
        }
        return .success(AIEndpoint(style: .openAICompatible, url: url, apiKey: key, model: name, reasoningEffort: reasoningEffort))
    }
}

/// One question for a model: its instructions, the text, and the JSON shape
/// the answer must have, for services that can hold an answer to one.
public struct AIQuestion: Equatable, Sendable {
    public var system: String
    public var user: String
    /// A JSON schema as JSON text.
    public var schemaJSON: String?
    public var maxTokens: Int
    /// Seconds the question may go without a byte back.
    public var timeout: Double

    public init(system: String, user: String, schemaJSON: String? = nil, maxTokens: Int, timeout: Double) {
        self.system = system
        self.user = user
        self.schemaJSON = schemaJSON
        self.maxTokens = maxTokens
        self.timeout = timeout
    }
}

/// The one way the app asks a cloud model anything (organizing a memory,
/// judging a chapter, testing the connection, choosing a chapter's cover):
/// how the request is written for each kind of service, how the answer's
/// text is read, and what a failure means (`AIFailure`).
public enum AIService {
    public static let anthropicMessagesURL = URL(string: "https://api.anthropic.com/v1/messages")!
    public static let anthropicVersion = "2026-10-21"
    public static let fallbackBeta = "server-side-fallback-2026-07-01"

    /// Whether an address is Anthropic's own (anthropic.com or a subdomain).
    public static func isAnthropic(_ address: String) -> Bool {
        guard let host = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() else { return false }
        return host == "anthropic.com" || host.hasSuffix(".anthropic.com")
    }

    /// The chat address of an OpenAI-compatible service, from the address
    /// the person typed: with or without `/chat/completions` at its end.
    public static func chatURL(from address: String) -> URL? {
        var base = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty else { return nil }
        if base.hasSuffix("/chat/completions") { return URL(string: base) }
        return URL(string: base + "/chat/completions")
    }

    /// The request's JSON body. Anthropic gets the answer's schema, and the
    /// models the app knows get low effort (short work, quick and cheap) and
    /// the server-side fallback where they have one; a model typed by hand
    /// gets the plain request unless adaptive reasoning effort is specified.
    /// OpenAI-compatible services get the plain chat request plus any
    /// provider-appropriate reasoning parameters when configured.
    public static func body(_ question: AIQuestion, for endpoint: AIEndpoint, temperature: Double? = nil) -> [String: Any] {
        bodyWithReasoningStatus(
            question,
            for: endpoint,
            temperature: temperature,
            stripReasoning: false,
            stripTemperature: false
        ).body
    }

    private static func bodyWithReasoningStatus(
        _ question: AIQuestion,
        for endpoint: AIEndpoint,
        temperature: Double?,
        stripReasoning: Bool,
        stripTemperature: Bool
    ) -> (body: [String: Any], injectedReasoning: Bool, injectedTemperature: Bool) {
        let shouldStrip = stripReasoning || AIReasoning.isReasoningRejected(url: endpoint.url, model: endpoint.model)
        let shouldStripTemperature = stripTemperature || AIReasoning.isTemperatureRejected(url: endpoint.url, model: endpoint.model)
        let modelCategory = AIReasoning.capability(baseURL: endpoint.url.absoluteString, model: endpoint.model).category
        switch endpoint.style {
        case .anthropic:
            var outputConfig: [String: Any] = [:]
            if let schemaJSON = question.schemaJSON,
               let schema = (try? JSONSerialization.jsonObject(with: Data(schemaJSON.utf8))) as? [String: Any] {
                outputConfig["format"] = ["type": "json_schema", "schema": schema]
            }
            var body: [String: Any] = [
                "model": endpoint.model,
                "max_tokens": question.maxTokens,
                "system": question.system,
                "messages": [["role": "user", "content": question.user]],
            ]
            if let known = ClaudeModel(rawValue: endpoint.model), known.supportsServerFallback {
                body["fallbacks"] = "default"
            }
            var injected = false
            if !shouldStrip {
                if let effort = endpoint.reasoningEffort {
                    injected = AIReasoning.applyAnthropicReasoning(
                        to: &body,
                        outputConfig: &outputConfig,
                        effort: effort,
                        model: endpoint.model,
                        questionMaxTokens: question.maxTokens
                    )
                } else if ClaudeModel(rawValue: endpoint.model) != nil {
                    outputConfig["effort"] = "low"
                    injected = true
                }
            }
            if !outputConfig.isEmpty { body["output_config"] = outputConfig }
            var injectedTemperature = false
            if let temperature,
               !shouldStripTemperature,
               body["thinking"] == nil,
               modelCategory != .pureReasoning,
               modelCategory != .fixedReasoning {
                body["temperature"] = temperature
                injectedTemperature = true
            }
            return (body, injected, injectedTemperature)
        case .openAICompatible:
            var body: [String: Any] = [
                "model": endpoint.model,
                "messages": [
                    ["role": "system", "content": question.system],
                    ["role": "user", "content": question.user],
                ],
            ]
            var injected = false
            if !shouldStrip, let effort = endpoint.reasoningEffort {
                injected = AIReasoning.applyOpenAICompatibleReasoning(
                    to: &body,
                    effort: effort,
                    baseURL: endpoint.url.absoluteString,
                    model: endpoint.model
                )
            }
            var injectedTemperature = false
            if let temperature,
               !shouldStripTemperature,
               modelCategory != .pureReasoning,
               modelCategory != .fixedReasoning {
                body["temperature"] = temperature
                injectedTemperature = true
            }
            return (body, injected, injectedTemperature)
        }
    }

    public static func request(_ question: AIQuestion, for endpoint: AIEndpoint, temperature: Double? = nil) -> URLRequest {
        requestWithReasoningStatus(
            question,
            for: endpoint,
            temperature: temperature,
            stripReasoning: false,
            stripTemperature: false
        ).request
    }

    private static func requestWithReasoningStatus(
        _ question: AIQuestion,
        for endpoint: AIEndpoint,
        temperature: Double?,
        stripReasoning: Bool,
        stripTemperature: Bool
    ) -> (request: URLRequest, injectedReasoning: Bool, injectedTemperature: Bool) {
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        request.timeoutInterval = question.timeout
        switch endpoint.style {
        case .anthropic:
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.setValue(endpoint.apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
            if ClaudeModel(rawValue: endpoint.model)?.supportsServerFallback == true {
                request.setValue(fallbackBeta, forHTTPHeaderField: "anthropic-beta")
            }
        case .openAICompatible:
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(endpoint.apiKey)", forHTTPHeaderField: "Authorization")
        }
        let built = bodyWithReasoningStatus(
            question,
            for: endpoint,
            temperature: temperature,
            stripReasoning: stripReasoning,
            stripTemperature: stripTemperature
        )
        request.httpBody = try? JSONSerialization.data(withJSONObject: built.body)
        return (request, built.injectedReasoning, built.injectedTemperature)
    }

    /// The model's text from a service's answer, or the failure it reports.
    public static func text(
        status: Int,
        headers: [String: String] = [:],
        body: Data,
        endpoint: AIEndpoint,
        now: Date = Date()
    ) throws -> String {
        guard (200..<300).contains(status) else {
            throw AIFailure.http(status: status, headers: headers, body: body, model: endpoint.model, key: endpoint.apiKey, now: now)
        }
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let text: String?
        switch endpoint.style {
        case .anthropic:
            if object["stop_reason"] as? String == "refusal" { throw AIFailure(.refused, status: status, model: endpoint.model) }
            let blocks = object["content"] as? [[String: Any]] ?? []
            let raw = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
            text = AIReasoning.stripThinkTags(from: raw)
        case .openAICompatible:
            let choice = (object["choices"] as? [[String: Any]])?.first
            let message = choice?["message"] as? [String: Any]
            if let refusal = message?["refusal"] as? String, !refusal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw AIFailure(.refused, status: status, model: endpoint.model, detail: ServiceErrorWords.shortened(refusal, key: endpoint.apiKey))
            }
            if let content = message?["content"] as? String {
                text = AIReasoning.stripThinkTags(from: content)
            } else if let parts = message?["content"] as? [[String: Any]] {
                let raw = parts
                    .filter { part in
                        let kind = (part["type"] as? String)?.lowercased()
                        return kind != "thinking" && kind != "reasoning"
                    }
                    .compactMap { $0["text"] as? String }
                    .joined()
                text = AIReasoning.stripThinkTags(from: raw)
            } else {
                text = nil
            }
            if (text ?? "").isEmpty, choice?["finish_reason"] as? String == "content_filter" {
                throw AIFailure(.refused, status: status, model: endpoint.model)
            }
        }
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        throw unreadable(object, body: body, status: status, endpoint: endpoint)
    }

    /// A success status without the model's text. Some gateways answer an
    /// error with 200: read its words the way a failure's are read.
    private static func unreadable(_ object: [String: Any], body: Data, status: Int, endpoint: AIEndpoint) -> AIFailure {
        // Nothing but blank lines: a busy service (DeepSeek) closing a
        // question it never started.
        if String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return AIFailure(.overloaded, status: status, model: endpoint.model, detail: "The answer was empty")
        }
        guard object["error"] != nil || object["base_resp"] != nil else {
            return .badAnswer("No text in the answer", answer: body, status: status, model: endpoint.model)
        }
        let words = ServiceErrorWords.read(body)
        var failure = AIFailure(.badAnswer, status: status, model: endpoint.model, detail: words.detail(status: status, key: endpoint.apiKey))
        let said = words.signs
        switch said.reason {
        case .periodQuota: failure.kind = .periodQuotaExhausted
        case .quota: failure.kind = .quotaUsedUp
        case .balance: failure.kind = .noBalance
        case .pace: failure.kind = .rateLimited
        case nil:
            if said.key {
                failure.kind = .badKey
            } else if said.modelMissing {
                failure.kind = .modelNotFound
            }
        }
        return failure
    }

    /// Sends the question and returns the model's text. Every failure comes
    /// out as an `AIFailure`; cancelling the task cancels the request.
    /// If an injected reasoning parameter is rejected with HTTP 400 or 422,
    /// remembers the rejection for `(url, model)` and transparently retries
    /// once with the reasoning parameter stripped.
    public static func ask(
        _ question: AIQuestion,
        of endpoint: AIEndpoint,
        temperature: Double? = nil,
        send: (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> String {
        let built = requestWithReasoningStatus(
            question,
            for: endpoint,
            temperature: temperature,
            stripReasoning: false,
            stripTemperature: false
        )
        let first = try await perform(built.request, send: send)
        if first.status == 400 || first.status == 422 {
            let responseText = String(decoding: first.data, as: UTF8.self)
            let rejectedReasoning = built.injectedReasoning && AIReasoning.looksLikeReasoningRejection(responseText)
            let rejectedTemperature = built.injectedTemperature && AIReasoning.looksLikeTemperatureRejection(responseText)
            if rejectedReasoning || rejectedTemperature {
                if rejectedReasoning {
                    AIReasoning.markReasoningRejected(url: endpoint.url, model: endpoint.model)
                }
                if rejectedTemperature {
                    AIReasoning.markTemperatureRejected(url: endpoint.url, model: endpoint.model)
                }
                let stripped = requestWithReasoningStatus(
                    question,
                    for: endpoint,
                    temperature: temperature,
                    stripReasoning: rejectedReasoning,
                    stripTemperature: rejectedTemperature
                ).request
                return try await answer(to: stripped, of: endpoint, send: send)
            }
        }
        return try text(status: first.status, headers: first.headers, body: first.data, endpoint: endpoint)
    }

    /// Sends a request already written for `endpoint` (one that carries
    /// pictures, say) and returns the model's text, read the way `ask`
    /// reads it: every failure an `AIFailure`.
    public static func answer(
        to request: URLRequest,
        of endpoint: AIEndpoint,
        send: (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> String {
        let reply = try await perform(request, send: send)
        return try text(status: reply.status, headers: reply.headers, body: reply.data, endpoint: endpoint)
    }

    private static func perform(
        _ request: URLRequest,
        send: (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> (status: Int, headers: [String: String], data: Data) {
        let data: Data
        let response: URLResponse
        let asked = Date()
        do {
            (data, response) = try await send(request)
        } catch {
            // How long it really waited: a busy service's keep-alive lines
            // can hold a question past its own time limit.
            throw try AIFailure.reading(error, waited: Date().timeIntervalSince(asked).rounded(.down))
        }
        let answer = response as? HTTPURLResponse
        var headers: [String: String] = [:]
        for (name, value) in answer?.allHeaderFields ?? [:] {
            headers[String(describing: name)] = String(describing: value)
        }
        return (answer?.statusCode ?? 0, headers, data)
    }
}
