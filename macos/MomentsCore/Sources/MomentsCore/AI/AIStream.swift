import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What one request used, as the service counted it.
public struct AIUsage: Codable, Equatable, Sendable {
    /// Everything read: new, and read from or written to the service's cache.
    public var input: Int
    /// Everything written, thinking included.
    public var output: Int

    public init(input: Int = 0, output: Int = 0) {
        self.input = input
        self.output = output
    }

    public static func + (left: AIUsage, right: AIUsage) -> AIUsage {
        AIUsage(input: left.input + right.input, output: left.output + right.output)
    }
}

/// Reads an answer while the model writes it (server-sent events), for both
/// kinds of service `AIService` speaks to. Feed it the lines as they come.
/// Thinking is left out; a refusal and an error in mid-answer are thrown.
public struct AIStreamReader: Sendable {
    public enum End: Equatable, Sendable {
        /// The model said it was finished.
        case finished
        /// It ran into its longest answer.
        case length
        /// The connection closed before the model was finished.
        case cut
    }

    public private(set) var usage = AIUsage()
    /// Nil until the service says why it stopped.
    public private(set) var end: End?
    /// Text came, or was started, so the request is paid for.
    public private(set) var hasText = false
    private let endpoint: AIEndpoint
    /// Lines that are no events: a service that answered in one piece.
    private var plain = ""

    public init(endpoint: AIEndpoint) {
        self.endpoint = endpoint
    }

    /// The text a line brings, empty for most.
    public mutating func read(_ line: String) throws -> String {
        guard line.hasPrefix("data:") else {
            let isFrame = line.hasPrefix(":") || line.hasPrefix("event:") || line.hasPrefix("id:") || line.hasPrefix("retry:")
            if !isFrame, plain.utf8.count < 4_000_000 { plain += line + "\n" }
            return ""
        }
        let data = Data(line.dropFirst(5).trimmingCharacters(in: .whitespaces).utf8)
        guard let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return "" }
        if event["error"] is [String: Any] || event["type"] as? String == "error" { throw failure(event, data) }
        let text = try endpoint.style == .anthropic ? anthropic(event) : openAI(event)
        if !text.isEmpty { hasText = true }
        return text
    }

    /// The end of the lines. An answer that came in one piece, from a
    /// service that does not stream, is returned whole.
    public mutating func close() throws -> String {
        guard end == nil else { return "" }
        guard !hasText, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            end = .cut
            return ""
        }
        let body = Data(plain.utf8)
        let text = try AIService.text(status: 200, body: body, endpoint: endpoint)
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        count(object["usage"])
        let choice = (object["choices"] as? [[String: Any]])?.first
        let reason = object["stop_reason"] as? String ?? choice?["finish_reason"] as? String
        end = reason == "max_tokens" || reason == "length" ? .length : .finished
        hasText = true
        return text
    }

    private mutating func anthropic(_ event: [String: Any]) throws -> String {
        switch event["type"] as? String {
        case "message_start":
            count((event["message"] as? [String: Any])?["usage"])
        case "content_block_start":
            return (event["content_block"] as? [String: Any])?["text"] as? String ?? ""
        case "content_block_delta":
            let delta = event["delta"] as? [String: Any]
            return delta?["type"] as? String == "text_delta" ? delta?["text"] as? String ?? "" : ""
        case "message_delta":
            count(event["usage"])
            try stop((event["delta"] as? [String: Any])?["stop_reason"] as? String)
        default:
            break
        }
        return ""
    }

    private mutating func openAI(_ event: [String: Any]) throws -> String {
        count(event["usage"])
        guard let choice = (event["choices"] as? [[String: Any]])?.first else { return "" }
        try stop(choice["finish_reason"] as? String)
        return (choice["delta"] as? [String: Any])?["content"] as? String ?? ""
    }

    private mutating func stop(_ reason: String?) throws {
        guard let reason, !reason.isEmpty else { return }
        switch reason {
        case "refusal", "content_filter": throw AIFailure(.refused, status: 200, model: endpoint.model)
        case "max_tokens", "length", "model_context_window_exceeded": end = .length
        default: end = .finished
        }
    }

    /// Later counts replace earlier ones: they are of the whole answer.
    private mutating func count(_ value: Any?) {
        guard let said = value as? [String: Any] else { return }
        func number(_ name: String) -> Int { (said[name] as? NSNumber)?.intValue ?? 0 }
        let read = number("input_tokens") + number("cache_read_input_tokens") + number("cache_creation_input_tokens")
        usage.input = max(usage.input, read, number("prompt_tokens"))
        usage.output = max(usage.output, number("output_tokens"), number("completion_tokens"))
    }

    /// An error told in mid-answer has no status of its own: Anthropic
    /// names its kind, and the words say the rest.
    private func failure(_ event: [String: Any], _ data: Data) -> AIFailure {
        let error = event["error"] as? [String: Any]
        let status: Int
        switch error?["type"] as? String {
        case "overloaded_error": status = 529
        case "rate_limit_error": status = 429
        case "authentication_error": status = 401
        case "billing_error": status = 402
        case "permission_error": status = 403
        case "invalid_request_error": status = 400
        default: status = (error?["code"] as? NSNumber)?.intValue ?? 500
        }
        return AIFailure.http(status: status, body: data, model: endpoint.model, key: endpoint.apiKey)
    }
}

/// An answer's status, headers, and its lines as they come. The app opens
/// one with `URLSession.bytes`; tests write their own.
public struct AIStreamedReply: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var lines: AsyncThrowingStream<String, any Error>

    public init(status: Int, headers: [String: String] = [:], lines: AsyncThrowingStream<String, any Error>) {
        self.status = status
        self.headers = headers
        self.lines = lines
    }
}

extension AIService {
    /// Sends `request` and hands on the text as it comes. Returns how the
    /// answer ended and what it used. A failure is an `AIFailure`; what came
    /// before it has already been handed on, and `used` was told its count.
    public static func stream(
        _ request: URLRequest,
        of endpoint: AIEndpoint,
        open: (URLRequest) async throws -> AIStreamedReply,
        used: (AIUsage) -> Void = { _ in },
        text: (String) throws -> Void
    ) async throws -> AIStreamReader.End {
        let asked = Date()
        var reader = AIStreamReader(endpoint: endpoint)
        defer { used(reader.usage) }
        do {
            let reply = try await open(request)
            guard (200..<300).contains(reply.status) else {
                var body = ""
                for try await line in reply.lines where body.utf8.count < 100_000 { body += line + "\n" }
                throw AIFailure.http(status: reply.status, headers: reply.headers, body: Data(body.utf8), model: endpoint.model, key: endpoint.apiKey)
            }
            for try await line in reply.lines {
                try Task.checkCancellation()
                let piece = try reader.read(line)
                if !piece.isEmpty { try text(piece) }
            }
            // A cancelled stream may just end.
            try Task.checkCancellation()
            let whole = try reader.close()
            if !whole.isEmpty { try text(whole) }
            return reader.end ?? .cut
        } catch let failure as AIFailure {
            throw failure
        } catch {
            throw try AIFailure.reading(error, waited: Date().timeIntervalSince(asked).rounded(.down))
        }
    }
}
