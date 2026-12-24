// high-risk: privacy: writes a chapter's words and small pictures into the request to the person's AI
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One request of a drawn film to the person's own AI: the instructions and
/// the talk so far, with pictures. This is the only place a drawn film's
/// pictures are written into a request; which ones may be is decided before
/// (`DrawnFilmPacket`), and the address, the key and the model are the ones
/// memories are organized with (`AIService`).
public struct DrawnFilmRequest: Equatable, Sendable {
    public enum Part: Equatable, Sendable {
        case text(String)
        /// Only a picture `DrawnFilmPicture` cleaned: no other image fits here.
        case picture(DrawnFilmPicture)
    }

    public struct Turn: Equatable, Sendable {
        public var isModel: Bool
        public var parts: [Part]

        public static func person(_ parts: [Part]) -> Turn { Turn(isModel: false, parts: parts) }
        /// What the model wrote before, given back to it as its own words.
        public static func model(_ text: String) -> Turn { Turn(isModel: true, parts: [.text(text)]) }
    }

    /// Thinking counts as writing on Anthropic's models, so this is well
    /// above the 15,000 or so a film's code takes.
    public static let longestAnswer = 64_000
    /// A model thinks before its first word: silence this long is a fault.
    public static let longestSilence: Double = 300

    public var system: String
    public var turns: [Turn]
    /// The longest answer that may be written to this one.
    public var longest = DrawnFilmRequest.longestAnswer

    public init(system: String, turns: [Turn]) {
        self.system = system
        self.turns = turns
    }

    /// The request, answered as a stream. `countsUsage` is false for a
    /// service that turned down being asked for its count.
    public func request(for endpoint: AIEndpoint, countsUsage: Bool = true) throws -> URLRequest {
        // The owner's limit holds for the whole talk, and a picture shown again is the same one.
        let pictures = Set(turns.flatMap(\.parts).compactMap { part -> Data? in if case .picture(let picture) = part { picture.jpeg } else { nil } })
        guard pictures.count <= DrawnFilmPacket.photoLimit else { throw AIFailure(.badRequest, detail: "too many pictures") }
        var endpoint = endpoint
        // The models the app knows are asked to organize with little thought;
        // a film needs some. A model typed by hand keeps its own way.
        if endpoint.style == .anthropic, endpoint.reasoningEffort == nil, ClaudeModel(rawValue: endpoint.model) != nil {
            endpoint.reasoningEffort = .medium
        }
        let question = AIQuestion(system: system, user: "", maxTokens: longest, timeout: Self.longestSilence)
        var request = AIService.request(question, for: endpoint)
        var body = AIService.body(question, for: endpoint)
        body["stream"] = true
        switch endpoint.style {
        case .anthropic:
            // Exactly as long as was reckoned, thinking included, and by this
            // model alone: another one stepping in would be paid for on top.
            body["max_tokens"] = longest
            if var thinking = body["thinking"] as? [String: Any], let budget = thinking["budget_tokens"] as? Int {
                thinking["budget_tokens"] = min(budget, max(1_024, longest / 2))
                body["thinking"] = thinking
            }
            body["fallbacks"] = nil
            request.setValue(nil, forHTTPHeaderField: "anthropic-beta")
            body["messages"] = turns.map { message($0) { ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": $0]] } }
        case .openAICompatible:
            if countsUsage { body["stream_options"] = ["include_usage": true] }
            let talk = turns.map { message($0) { ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + $0]] } }
            body["messages"] = [["role": "system", "content": system] as [String: Any]] + talk
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        return request
    }

    private func message(_ turn: Turn, picture: (String) -> [String: Any]) -> [String: Any] {
        // Some services take a list only from the person.
        if turn.isModel {
            let words = turn.parts.map { part -> String in if case .text(let text) = part { text } else { "" } }.joined()
            return ["role": "assistant", "content": words]
        }
        let content = turn.parts.map { part -> [String: Any] in
            switch part {
            case .text(let text): ["type": "text", "text": text]
            case .picture(let cleaned): picture(cleaned.jpeg.base64EncodedString())
            }
        }
        return ["role": "user", "content": content]
    }

    /// Sends it through the app's throttle as the person's own request, and
    /// hands on the text as it comes. It is sent again only when the service
    /// turned it down for a setting it does not take, before any answer:
    /// nothing is paid for twice.
    public func ask(
        _ endpoint: AIEndpoint,
        throttle: AIThrottle,
        open: @escaping @Sendable (URLRequest) async throws -> AIStreamedReply,
        used: @escaping @Sendable (AIUsage) -> Void = { _ in },
        text: @escaping @Sendable (String) throws -> Void
    ) async throws -> AIStreamReader.End {
        let ended = End()
        _ = try await throttle.ask(endpoint, .person) {
            var countsUsage = true
            var tries = 0
            while true {
                // Stopped after a refusal: nothing more is sent.
                try Task.checkCancellation()
                var isAnswered = false
                do {
                    let request = try request(for: endpoint, countsUsage: countsUsage)
                    let end = try await AIService.stream(request, of: endpoint, open: { request in
                        let reply = try await open(request)
                        isAnswered = (200..<300).contains(reply.status)
                        return reply
                    }, used: used, text: text)
                    await ended.set(end)
                    return ""
                } catch let failure as AIFailure where failure.kind == .badRequest && tries < 2 && !isAnswered && !Self.isBlind(failure) {
                    tries += 1
                    if countsUsage, endpoint.style == .openAICompatible, failure.detail.lowercased().contains("stream_options") {
                        countsUsage = false
                    } else if endpoint.reasoningEffort != nil || (endpoint.style == .anthropic && ClaudeModel(rawValue: endpoint.model) != nil),
                              AIReasoning.looksLikeReasoningRejection(failure.detail),
                              !AIReasoning.isReasoningRejected(url: endpoint.url, model: endpoint.model) {
                        AIReasoning.markReasoningRejected(url: endpoint.url, model: endpoint.model)
                    } else {
                        throw failure
                    }
                }
            }
        }
        return await ended.value
    }

    /// The Claude models for a film while the person named none, the best one
    /// first (owner, 2026-12-23): Haiku organizes notes well and draws poorly.
    public static let claudeModels = ["claude-opus-5-6", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"]

    /// Asks the first of `endpoints`, and the next one only when the key
    /// cannot use the model: turned down before any answer, so nothing is
    /// paid for twice. `switched` hears of the other model once it answers.
    public func ask(
        firstOf endpoints: [AIEndpoint],
        throttle: AIThrottle,
        open: @escaping @Sendable (URLRequest) async throws -> AIStreamedReply,
        isNext: Bool = false,
        switched: @escaping @Sendable (AIEndpoint) async -> Void,
        used: @escaping @Sendable (AIUsage) -> Void = { _ in },
        text: @escaping @Sendable (String) throws -> Void
    ) async throws -> AIStreamReader.End {
        guard let first = endpoints.first else { throw AIFailure(.notSetUp) }
        let answer = Answer()
        do {
            return try await ask(first, throttle: throttle, open: { request in
                let reply = try await open(request)
                if (200..<300).contains(reply.status) {
                    await answer.begin()
                    if isNext { await switched(first) }
                }
                return reply
            }, used: used, text: text)
        } catch let failure as AIFailure where endpoints.count > 1 && Self.lacksModel(failure) {
            guard await !answer.hasBegun else { throw failure }
            try Task.checkCancellation()
            return try await ask(firstOf: Array(endpoints.dropFirst()), throttle: throttle, open: open, isNext: true, switched: switched, used: used, text: text)
        }
    }

    private actor Answer {
        private(set) var hasBegun = false
        func begin() { hasBegun = true }
    }

    /// The key works, but not for this model. Opus 5.6 also turns down an
    /// organization that keeps no data, as a bad request.
    static func lacksModel(_ failure: AIFailure) -> Bool {
        switch failure.kind {
        case .modelNotFound, .forbidden: true
        case .badRequest: failure.detail.lowercased().contains("retention")
        default: false
        }
    }

    private actor End {
        private(set) var value = AIStreamReader.End.cut
        func set(_ value: AIStreamReader.End) { self.value = value }
    }

    /// The service turned the request down because the model takes no
    /// pictures. No service has a code for it, so its words are read.
    public static func isBlind(_ failure: AIFailure) -> Bool {
        guard [.badRequest, .modelNotFound, .other].contains(failure.kind) else { return false }
        let words = failure.detail.lowercased()
        guard ["image", "vision", "multimodal", "multi-modal", "图片", "图像", "多模态"].contains(where: words.contains) else { return false }
        // About one picture, not about pictures: the model can see.
        return !["too large", "size", "dimension", "decode", "corrupt", "过大"].contains(where: words.contains)
    }
}
