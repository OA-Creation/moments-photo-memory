import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MomentsCore

/// What a drawn film's request holds, and what happens when it is turned
/// down. Every answer here is written by hand; nothing is sent.
final class DrawnFilmRequestTests: XCTestCase {
    private let claude = AIEndpoint.anthropic(apiKey: "test-key", model: "claude-opus-5-5")
    private let other = AIEndpoint(style: .openAICompatible, url: URL(string: "https://ai.example.org/v1/chat/completions")!, apiKey: "test-key", model: "test-film-model")
    private let talk = DrawnFilmRequest(system: "Rules", turns: [
        .person([.text("p1"), .picture(DrawnFilmRequestTests.picture(1))]), .model("first half"), .person([.text("go on")]),
    ])

    /// The smallest JPEG `DrawnFilmPicture` takes, told apart by `mark`.
    private static func picture(_ mark: UInt8) -> DrawnFilmPicture {
        DrawnFilmPicture(cleaning: Data([0xFF, 0xD8, 0xFF, 0xC0, 0, 8, 8, 0, 1, 0, 1, 0, 0xFF, 0xDA, 0, 2, mark, 0xFF, 0xD9]))!
    }

    override func setUp() { AIReasoning.clearRejectionCacheForTesting() }

    // MARK: What is sent

    func testAnthropicRequestHoldsTheTalkAndNothingElse() throws {
        let request = try talk.request(for: claude)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key")
        XCTAssertEqual(String(decoding: request.httpBody ?? Data(), as: UTF8.self), """
        {"max_tokens":64000,"messages":[\
        {"content":[{"text":"p1","type":"text"},{"source":{"data":"/9j/wAAICAABAAEA/9oAAgH/2Q==","media_type":"image/jpeg","type":"base64"},"type":"image"}],"role":"user"},\
        {"content":"first half","role":"assistant"},{"content":[{"text":"go on","type":"text"}],"role":"user"}],\
        "model":"claude-opus-5-5","output_config":{"effort":"medium"},"stream":true,"system":"Rules"}
        """)
    }

    /// What the allowance reckoned with is what the service is told, however
    /// much thinking is asked for, and no second model answers on top.
    func testTheLongestAnswerIsWrittenAsReckoned() throws {
        for model in ["claude-haiku-4-5", "claude-opus-5-5", "claude-sonnet-5-5", "claude-opus-5-6"] {
            for effort in [nil, AIReasoningEffort.none, .low, .medium, .high, .enabled] {
                for longest in [6_000, 64_000] {
                    var endpoint = AIEndpoint.anthropic(apiKey: "test-key", model: model)
                    endpoint.reasoningEffort = effort
                    var talk = talk
                    talk.longest = longest
                    let request = try talk.request(for: endpoint)
                    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                    XCTAssertEqual(body["max_tokens"] as? Int, longest, model)
                    XCTAssertNil(body["fallbacks"])
                    XCTAssertNil(request.value(forHTTPHeaderField: "anthropic-beta"))
                    if let budget = (body["thinking"] as? [String: Any])?["budget_tokens"] as? Int {
                        XCTAssertLessThan(budget, longest)
                    }
                }
            }
        }
    }

    func testOpenAIRequestHoldsTheTalkAndNothingElse() throws {
        let request = try talk.request(for: other)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        XCTAssertEqual(String(decoding: request.httpBody ?? Data(), as: UTF8.self), """
        {"messages":[{"content":"Rules","role":"system"},\
        {"content":[{"text":"p1","type":"text"},{"image_url":{"url":"data:image/jpeg;base64,/9j/wAAICAABAAEA/9oAAgH/2Q=="},"type":"image_url"}],"role":"user"},\
        {"content":"first half","role":"assistant"},{"content":[{"text":"go on","type":"text"}],"role":"user"}],\
        "model":"test-film-model","stream":true,"stream_options":{"include_usage":true}}
        """)
    }

    /// The owner's limit, over all turns; the same picture shown again counts once.
    func testMoreThanTwelvePicturesAreNeverWritten() throws {
        let twelve = (1...12).map { DrawnFilmRequest.Part.picture(Self.picture($0)) }
        XCTAssertNoThrow(try DrawnFilmRequest(system: "", turns: [.person(twelve), .model("film"), .person(twelve)]).request(for: other))
        XCTAssertThrowsError(try DrawnFilmRequest(system: "", turns: [.person(twelve), .model("film"), .person([.picture(Self.picture(13))])]).request(for: other))
    }

    // MARK: Turned down

    /// The answer had begun and is paid for: an error in it that reads like
    /// a refused setting does not send the request again.
    func testErrorInMidAnswerIsNotSentAgain() async throws {
        let box = StreamingService([.lines([
            #"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"half"}}"#,
            #"data: {"type":"error","error":{"type":"invalid_request_error","message":"unexpected thinking block"}}"#,
        ])])
        do { _ = try await ask(claude, box); XCTFail("no failure") } catch let failure as AIFailure { XCTAssertEqual(failure.kind, .badRequest) }
        XCTAssertEqual(box.sent, 1)
        XCTAssertEqual(box.pieces, ["half"])
    }

    /// The person named no model: a key without the first ones gets the next.
    func testAKeyWithoutTheModelGetsTheNextOne() async throws {
        let models = DrawnFilmRequest.claudeModels.map { AIEndpoint.anthropic(apiKey: "test-key", model: $0) }
        let tried = Tried()
        let box = StreamingService([
            .status(404, #"{"type":"error","error":{"type":"not_found_error","message":"model: claude-opus-5-6"}}"#),
            .status(403, #"{"type":"error","error":{"type":"permission_error","message":"Your API key does not have permission to use the specified resource."}}"#),
            .lines([#"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"film"}}"#]),
        ])
        _ = try await talk.ask(firstOf: models, throttle: AIThrottle(), open: box.open, switched: { await tried.add($0.model) }, text: box.take)
        XCTAssertEqual(box.pieces, ["film"])
        XCTAssertEqual(box.sent, 3)
        let names = await tried.models
        XCTAssertEqual(names, ["claude-sonnet-5-5"], "only the one that answered")

        // A key that may use nothing says nothing about any one model.
        let refused = StreamingService(models.map { _ in .status(403, #"{"type":"error","error":{"type":"permission_error","message":"no permission"}}"#) })
        do {
            _ = try await talk.ask(firstOf: models, throttle: AIThrottle(), open: refused.open, switched: { XCTFail($0.model) }, text: refused.take)
            XCTFail("no failure")
        } catch let failure as AIFailure { XCTAssertEqual(failure.kind, .forbidden) }
        XCTAssertEqual(refused.sent, 4)
    }

    /// Any other failure, an answer that had begun and a single named model
    /// all end there.
    func testTheNextModelIsNotAskedForAnythingElse() async throws {
        let models = DrawnFilmRequest.claudeModels.map { AIEndpoint.anthropic(apiKey: "test-key", model: $0) }
        let missing = #"{"type":"error","error":{"type":"not_found_error","message":"model: x"}}"#
        let begun = StreamingService.Answer.lines([
            #"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"half"}}"#,
            #"data: {"type":"error","error":{"type":"permission_error","message":"no permission"}}"#,
        ])
        for (answer, endpoints) in [
            (.status(401, #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#), models),
            (begun, models), (.status(404, missing), [models[0]]),
        ] as [(StreamingService.Answer, [AIEndpoint])] {
            let box = StreamingService([answer])
            do {
                _ = try await talk.ask(firstOf: endpoints, throttle: AIThrottle(), open: box.open, switched: { XCTFail($0.model) }, text: box.take)
                XCTFail("no failure")
            } catch is AIFailure {}
            XCTAssertEqual(box.sent, 1)
        }
        XCTAssertTrue(DrawnFilmRequest.lacksModel(AIFailure(.badRequest, detail: "Data retention settings do not allow this model")))
        XCTAssertFalse(DrawnFilmRequest.lacksModel(AIFailure(.badRequest, detail: "too long")))
    }

    private actor Tried {
        private(set) var models: [String] = []
        func add(_ model: String) { models.append(model) }
    }

    /// Stopped by the person while the service was turning it down.
    func testStoppedAfterARefusalIsNotSentAgain() async throws {
        let box = StreamingService([.status(400, #"{"error":{"message":"Unknown parameter: stream_options"}}"#)])
        let (talk, endpoint) = (talk, other)
        let task = Task {
            try await talk.ask(endpoint, throttle: AIThrottle(), open: { request in
                let reply = try await box.open(request)
                withUnsafeCurrentTask { $0?.cancel() }
                return reply
            }, text: box.take)
        }
        do { _ = try await task.value; XCTFail("not cancelled") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(box.sent, 1)
    }

    /// A setting the service does not take is left out and asked once more;
    /// it was turned down before any answer, so nothing was paid.
    func testSettingTheServiceDoesNotTakeIsLeftOut() async throws {
        let box = StreamingService([.status(400, #"{"error":{"message":"Unknown parameter: stream_options"}}"#), .lines([#"data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}"#])])
        _ = try await ask(other, box)
        XCTAssertEqual(box.sent, 2)
        XCTAssertFalse(box.lastBody.contains("stream_options"))
        XCTAssertEqual(box.pieces, ["ok"])
    }

    func testModelThatTakesNoPicturesIsTold() async throws {
        let answers = [
            #"{"error":{"message":"This model does not support image input"}}"#,
            #"{"error":{"message":"unknown variant `image_url`, expected `text`"}}"#,
            #"{"error":{"message":"Invalid parameter: image_url is not supported by this model"}}"#,
        ]
        for answer in answers {
            let box = StreamingService([.status(400, answer)])
            do { _ = try await ask(other, box); XCTFail("no failure") } catch let failure as AIFailure { XCTAssertTrue(DrawnFilmRequest.isBlind(failure), answer) }
            XCTAssertEqual(box.sent, 1)
            XCTAssertFalse(AIReasoning.isReasoningRejected(url: other.url, model: other.model), answer)
        }
        XCTAssertFalse(DrawnFilmRequest.isBlind(AIFailure(.badRequest, detail: "image exceeds the maximum size")))
        XCTAssertFalse(DrawnFilmRequest.isBlind(AIFailure(.badKey, detail: "image")))
    }

    private func ask(_ endpoint: AIEndpoint, _ box: StreamingService) async throws -> AIStreamReader.End {
        try await talk.ask(endpoint, throttle: AIThrottle(), open: box.open, used: box.count, text: box.take)
    }
}
