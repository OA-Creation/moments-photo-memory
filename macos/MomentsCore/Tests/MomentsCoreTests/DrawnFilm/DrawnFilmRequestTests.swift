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
        {"fallbacks":"default","max_tokens":64000,"messages":[\
        {"content":[{"text":"p1","type":"text"},{"source":{"data":"/9j/wAAICAABAAEA/9oAAgH/2Q==","media_type":"image/jpeg","type":"base64"},"type":"image"}],"role":"user"},\
        {"content":"first half","role":"assistant"},{"content":[{"text":"go on","type":"text"}],"role":"user"}],\
        "model":"claude-opus-5-5","output_config":{"effort":"medium"},"stream":true,"system":"Rules"}
        """)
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
