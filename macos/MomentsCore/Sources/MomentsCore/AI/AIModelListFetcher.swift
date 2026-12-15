import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One model entry returned by a provider's `/models` endpoint.
public struct AIModelOption: Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var displayName: String?

    /// Friendly label for pickers: `displayName` when distinct, otherwise `id`.
    public var label: String {
        guard let displayName, !displayName.isEmpty, displayName != id else { return id }
        return "\(displayName) (\(id))"
    }

    public init(id: String, displayName: String? = nil) {
        self.id = id
        self.displayName = displayName
    }
}

/// Fetches and parses available models from OpenAI-compatible (`/v1/models`,
/// `/api/v3/models`, `/api/paas/v4/models`, `/v2/models`, etc.), Anthropic
/// (`/v1/models`), Gemini and Ollama endpoints, while opportunistically
/// warming `AIReasoning`'s Level-1 metadata cache.
public enum AIModelListFetcher {
    public static let anthropicModelsURL = URL(string: "https://api.anthropic.com/v1/models")!
    public static let defaultTimeout: TimeInterval = 15

    /// Derives the models-listing URL from a configured base address.
    public static func modelsURL(from address: String) -> URL? {
        var base = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty else { return nil }

        if AIService.isAnthropic(base) {
            return anthropicModelsURL
        }

        for suffix in ["/chat/completions", "/messages"] where base.lowercased().hasSuffix(suffix) {
            base = String(base.dropLast(suffix.count))
            while base.hasSuffix("/") { base.removeLast() }
            break
        }

        if base.lowercased().hasSuffix("/models") {
            return URL(string: base)
        }

        guard let parsed = URL(string: base),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = parsed.host, !host.isEmpty else {
            return nil
        }

        if parsed.path.isEmpty || parsed.path == "/" {
            return URL(string: base + "/v1/models")
        }
        return URL(string: base + "/models")
    }

    /// Builds an authenticated `GET` request for the provider's model list.
    public static func request(
        baseURL: String,
        apiKey: String,
        timeout: TimeInterval = defaultTimeout
    ) -> Result<URLRequest, AIFailure> {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            return .failure(AIFailure(.notSetUp, detail: "no key"))
        }
        guard let url = modelsURL(from: baseURL) else {
            return .failure(AIFailure(.notSetUp, detail: "no address"))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        if AIService.isAnthropic(baseURL) {
            request.setValue(trimmedKey, forHTTPHeaderField: "x-api-key")
            request.setValue(AIService.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        } else {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }
        return .success(request)
    }

    /// Fetches the model list and caches any reasoning metadata returned by the provider.
    public static func fetch(
        baseURL: String,
        apiKey: String,
        timeout: TimeInterval = defaultTimeout,
        now: Date = Date(),
        send: (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> [AIModelOption] {
        let req = try request(baseURL: baseURL, apiKey: apiKey, timeout: timeout).get()
        let data: Data
        let response: URLResponse
        let started = Date()
        do {
            (data, response) = try await send(req)
        } catch {
            throw try AIFailure.reading(error, waited: Date().timeIntervalSince(started).rounded(.down))
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        var headers: [String: String] = [:]
        for (name, value) in http?.allHeaderFields ?? [:] {
            headers[String(describing: name)] = String(describing: value)
        }
        guard (200..<300).contains(status) else {
            throw AIFailure.http(status: status, headers: headers, body: data, key: apiKey, now: now)
        }
        cacheReasoningMetadata(from: data, baseURL: baseURL)
        return try parseModels(data: data, baseURL: baseURL, status: status)
    }

    /// Parses OpenAI / Anthropic / OpenRouter (`{ "data": [...] }`) and
    /// Gemini / Ollama (`{ "models": [...] }`) model list JSON payloads.
    public static func parseModels(
        data: Data,
        baseURL: String = "",
        status: Int? = nil
    ) throws -> [AIModelOption] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AIFailure.badAnswer("Model list is not a JSON object", answer: data, status: status)
        }

        let rawItems: [[String: Any]]
        if let dataItems = root["data"] as? [[String: Any]] {
            rawItems = dataItems
        } else if let modelItems = root["models"] as? [[String: Any]] {
            rawItems = modelItems
        } else if root["error"] != nil {
            throw AIFailure.http(status: status ?? 400, body: data)
        } else {
            throw AIFailure.badAnswer("Model list has no data array", answer: data, status: status)
        }

        var seen: Set<String> = []
        var options: [AIModelOption] = []
        let isAnthropic = AIService.isAnthropic(baseURL)

        for item in rawItems {
            let rawID = (item["id"] as? String) ?? (item["name"] as? String)
            guard let rawID else { continue }
            var id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            if id.hasPrefix("models/") {
                id = String(id.dropFirst("models/".count))
            }
            guard !id.isEmpty, !isNonChatUtilityModel(id), seen.insert(id).inserted else { continue }
            let rawDisplay = (item["display_name"] as? String)
                ?? (item["displayName"] as? String)
                ?? (item["name"] as? String)
            let cleanedDisplay: String? = {
                guard let value = rawDisplay?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !value.isEmpty,
                      value != id,
                      value != "models/\(id)" else {
                    return nil
                }
                return value
            }()
            options.append(AIModelOption(id: id, displayName: cleanedDisplay))
        }

        // Preserve Anthropic's newest-first order; sort other catalogs alphabetically.
        if !isAnthropic {
            options.sort { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
        }
        return options
    }

    /// Opportunistically extracts Level-1 reasoning metadata from `/models` payloads
    /// and feeds `AIReasoning`'s cache.
    public static func cacheReasoningMetadata(from data: Data, baseURL: String) {
        if AIService.isAnthropic(baseURL) {
            let parsed = AIReasoning.parseAnthropicModelsMetadata(data)
            if !parsed.isEmpty { AIReasoning.cacheCapabilities(parsed, baseURL: baseURL) }
            return
        }
        let openRouterParsed = AIReasoning.parseOpenRouterModelsMetadata(data)
        if !openRouterParsed.isEmpty {
            AIReasoning.cacheCapabilities(openRouterParsed, baseURL: baseURL)
        }
        let geminiParsed = AIReasoning.parseGeminiModelsMetadata(data)
        if !geminiParsed.isEmpty {
            AIReasoning.cacheCapabilities(geminiParsed, baseURL: baseURL)
        }
    }

    /// Filters out clearly non-chat utility models (embeddings, speech, image-only,
    /// moderation, rerank) while keeping every chat / general / custom model ID.
    private static func isNonChatUtilityModel(_ id: String) -> Bool {
        let lower = id.lowercased()
        let excludedSubstrings = [
            "text-embedding",
            "embedding-",
            "-embedding",
            "whisper",
            "tts-",
            "-tts",
            "dall-e",
            "moderation",
            "rerank",
            "babbage-002",
            "davinci-002",
            "sora-",
            "gpt-image-",
            "text-to-speech",
            "speech-to-text",
        ]
        return excludedSubstrings.contains { lower.contains($0) }
    }
}
