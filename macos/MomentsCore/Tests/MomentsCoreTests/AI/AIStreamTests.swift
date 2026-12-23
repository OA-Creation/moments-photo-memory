import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MomentsCore

/// How an answer is read while the model writes it. Every answer here is
/// written by hand; nothing is sent.
final class AIStreamTests: XCTestCase {
    private let claude = AIEndpoint.anthropic(apiKey: "test-key", model: "claude-opus-5-5")
    private let other = AIEndpoint(style: .openAICompatible, url: URL(string: "https://ai.example.org/v1/chat/completions")!, apiKey: "test-key", model: "test-film-model")

    func testAnthropicAnswerComesInPiecesWithoutItsThinking() async throws {
        let box = StreamingService([.lines([
            "event: message_start", #"data: {"type":"message_start","message":{"usage":{"input_tokens":900,"cache_read_input_tokens":100,"output_tokens":1}}}"#,
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"hmm"}}"#, "", ": ping",
            #"data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"//# film"}}"#,
            #"data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":" {}"}}"#,
            #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":700}}"#, #"data: {"type":"message_stop"}"#,
        ])])
        let end = try await ask(claude, box)
        XCTAssertEqual(end, .finished)
        XCTAssertEqual(box.pieces, ["//# film", " {}"])
        XCTAssertEqual(box.usage, AIUsage(input: 1000, output: 700))
    }

    func testOpenAIAnswerThatRunsIntoItsLimit() async throws {
        let box = StreamingService([.lines([
            #"data: {"choices":[{"delta":{"role":"assistant","content":""}}]}"#, #"data: {"choices":[{"delta":{"reasoning_content":"hmm"}}]}"#,
            #"data: {"choices":[{"delta":{"content":"half"}}]}"#, #"data: {"choices":[{"delta":{},"finish_reason":"length"}]}"#,
            #"data: {"choices":[],"usage":{"prompt_tokens":50,"completion_tokens":60}}"#, "data: [DONE]",
        ])])
        let end = try await ask(other, box)
        XCTAssertEqual(end, .length)
        XCTAssertEqual(box.pieces, ["half"])
        XCTAssertEqual(box.usage, AIUsage(input: 50, output: 60))
    }

    func testServiceThatDoesNotStreamIsReadWhole() async throws {
        let box = StreamingService([.lines([#"{"choices":[{"message":{"content":"all of it"},"finish_reason":"stop"}],"#, #""usage":{"prompt_tokens":5,"completion_tokens":6}}"#])])
        let end = try await ask(other, box)
        XCTAssertEqual(end, .finished)
        XCTAssertEqual(box.pieces, ["all of it"])
        XCTAssertEqual(box.usage, AIUsage(input: 5, output: 6))
    }

    /// Some models think aloud in their text, and the tags come in pieces.
    func testThinkingWrittenIntoTheTextIsLeftOut() async throws {
        func answer(_ pieces: [String]) async throws -> String {
            let box = StreamingService([.lines(pieces.map { #"data: {"choices":[{"delta":{"content":"\#($0)"}}]}"# } + [#"data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"#])])
            _ = try await ask(other, box)
            return box.pieces.joined()
        }
        let cases: [([String], String)] = [
            (["<think>", "hmm", "</think>", "text"], "text"), (["a <th", "ink>h", "mm</thi", "nk> b"], "a  b"),
            (["x < 3", " <", "t"], "x < 3 <t"), (["a <thi"], "a <thi"), (["<think>never closed"], ""),
        ]
        for (pieces, text) in cases {
            let got = try await answer(pieces)
            XCTAssertEqual(got, text, "\(pieces)")
        }
    }

    func testAnswerThatIsNoSuccessOrHoldsNothing() async throws {
        do { _ = try await ask(other, StreamingService([.status(401, #"{"error":{"message":"bad key"}}"#)])); XCTFail("no failure") } catch let failure as AIFailure { XCTAssertEqual(failure.kind, .badKey) }
        let box = StreamingService([.lines(["", ": wait", "data: [DONE]"])])
        let end = try await ask(other, box)
        XCTAssertEqual(end, .cut)
        XCTAssertEqual(box.pieces, [])
    }

    /// Closed early without an error: said to be cut, never finished.
    func testConnectionThatJustCloses() async throws {
        let box = StreamingService([.lines([#"data: {"choices":[{"delta":{"content":"half"}}]}"#])])
        let end = try await ask(other, box)
        XCTAssertEqual(end, .cut)
    }

    /// Lost half-way: what came is kept and counted, and nothing is sent again.
    func testLostConnectionKeepsWhatCameAndIsNotSentAgain() async throws {
        let box = StreamingService([.lines([
            #"data: {"type":"message_start","message":{"usage":{"input_tokens":900,"output_tokens":1}}}"#,
            #"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"half"}}"#,
        ], then: URLError(.networkConnectionLost))])
        do { _ = try await ask(claude, box); XCTFail("no failure") } catch let failure as AIFailure { XCTAssertTrue(failure.fixesItself) }
        XCTAssertEqual(box.pieces, ["half"])
        XCTAssertEqual(box.usage.input, 900)
        XCTAssertEqual(box.sent, 1)
    }

    /// Minutes of writing are no wait: only silence before the loss is.
    func testConnectionLostAfterALongAnswerIsNoBusyService() async throws {
        for (silence, kind) in [(1.0, AIFailure.Kind.offline), (90, .overloaded)] {
            // Asked, opened, one line two minutes later, then silence.
            var clock = [0, 1, 121, 121 + silence].map { Date(timeIntervalSince1970: $0) }
            let box = StreamingService([.lines([#"data: {"choices":[{"delta":{"content":"a"}}]}"#], then: NSError(domain: NSURLErrorDomain, code: -1005))])
            do {
                _ = try await AIService.stream(URLRequest(url: other.url), of: other, open: box.open, now: { clock.removeFirst() }, text: box.take)
                XCTFail("no failure")
            } catch let failure as AIFailure { XCTAssertEqual(failure.kind, kind) }
        }
    }

    /// The model was finished before the connection was lost: the whole
    /// answer is there and paid for.
    func testLostAfterTheEndIsFinished() async throws {
        let cases: [(AIEndpoint, [String])] = [
            (other, [#"data: {"choices":[{"delta":{"content":"all"},"finish_reason":"stop"}]}"#]),
            (claude, [#"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"all"}}"#, #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#]),
        ]
        for (endpoint, lines) in cases {
            let box = StreamingService([.lines(lines, then: URLError(.networkConnectionLost))])
            let end = try await ask(endpoint, box)
            XCTAssertEqual(end, .finished)
            XCTAssertEqual(box.pieces, ["all"])
        }
    }

    /// A service that says it is done and leaves the connection open is not
    /// waited for: nothing after its last word is read.
    func testNothingIsReadAfterTheServiceIsDone() async throws {
        let cases: [(AIEndpoint, [String])] = [
            (other, [#"data: {"choices":[{"delta":{"content":"all"}}]}"#, "data: [DONE]", #"data: {"error":{"message":"late"}}"#]),
            (claude, [#"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#, #"data: {"type":"message_stop"}"#, #"data: {"type":"error","error":{}}"#]),
        ]
        for (endpoint, lines) in cases {
            let end = try await ask(endpoint, StreamingService([.lines(lines)]))
            XCTAssertEqual(end, .finished)
        }
    }

    /// Only a reason that says so is a finish. Every other one, known today
    /// or not, leaves half an answer, however properly the stream ends.
    func testOnlyAKnownReasonIsAFinish() async throws {
        let reasons: [(AIEndpoint, String, AIStreamReader.End)] = [
            (other, "stop", .finished), (claude, "end_turn", .finished), (claude, "stop_sequence", .finished),
            (other, "length", .length), (claude, "max_tokens", .length), (claude, "model_context_window_exceeded", .length),
            (other, "insufficient_system_resource", .cut), (other, "aborted", .cut), (other, "network_error", .cut),
            (other, "repetition_truncation", .cut), (other, "tool_calls", .cut), (other, "error", .cut), (other, "never_heard_of", .cut),
            (claude, "pause_turn", .cut), (claude, "tool_use", .cut), (claude, "never_heard_of", .cut),
        ]
        for (endpoint, reason, expected) in reasons {
            let isClaude = endpoint.style == .anthropic
            let streamed = isClaude ? [
                #"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"text"}}"#,
                #"data: {"type":"message_delta","delta":{"stop_reason":"\#(reason)"}}"#, #"data: {"type":"message_stop"}"#,
            ] : [
                #"data: {"choices":[{"delta":{"content":"text"},"finish_reason":null}]}"#,
                #"data: {"choices":[{"delta":{},"finish_reason":"\#(reason)"}]}"#, "data: [DONE]",
            ]
            let whole = isClaude
                ? #"{"content":[{"type":"text","text":"text"}],"stop_reason":"\#(reason)"}"#
                : #"{"choices":[{"message":{"content":"text"},"finish_reason":"\#(reason)"}]}"#
            for lines in [streamed, [whole]] {
                let box = StreamingService([.lines(lines)])
                let end = try await ask(endpoint, box)
                XCTAssertEqual(end, expected, "\(reason), \(lines.count) lines")
                XCTAssertEqual(box.pieces, ["text"], reason)
            }
        }
    }

    /// No reason, but the end each kind of service puts to a whole answer.
    func testAnswerWithoutAReasonIsFinishedWhenItEndsAsItShould() async throws {
        let openAI = #"data: {"choices":[{"delta":{"content":"text"}}]}"#
        let anthropic = #"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"text"}}"#
        let cases: [(AIEndpoint, [String], AIStreamReader.End)] = [
            (other, [openAI, "data: [DONE]"], .finished), (other, [openAI], .cut),
            (claude, [anthropic, #"data: {"type":"message_stop"}"#], .finished), (claude, [anthropic], .cut),
            (other, [#"{"choices":[{"message":{"content":"text"}}]}"#], .finished),
            (claude, [#"{"content":[{"type":"text","text":"text"}]}"#], .finished),
        ]
        for (endpoint, lines, expected) in cases {
            let end = try await ask(endpoint, StreamingService([.lines(lines)]))
            XCTAssertEqual(end, expected, "\(lines)")
        }
    }

    /// Zhipu's and Tencent's word for a filtered answer.
    func testFilteredAnswerIsRefused() async throws {
        for reason in ["content_filter", "sensitive"] {
            let lines = [#"data: {"choices":[{"delta":{"content":"half"},"finish_reason":"\#(reason)"}]}"#, "data: [DONE]"]
            do { _ = try await ask(other, StreamingService([.lines(lines)])); XCTFail("no failure") } catch let failure as AIFailure { XCTAssertEqual(failure.kind, .refused) }
        }
    }

    func testErrorsInMidAnswerAreReadByTheirKind() async throws {
        let cases: [(AIEndpoint, String, AIFailure.Kind)] = [
            (claude, #"data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#, .overloaded),
            (claude, #"data: {"type":"message_delta","delta":{"stop_reason":"refusal"},"usage":{}}"#, .refused),
            (other, #"data: {"choices":[{"delta":{},"finish_reason":"content_filter"}]}"#, .refused),
            (other, #"data: {"choices":[{"delta":{"refusal":"I can't"}}]}"#, .refused),
            (other, #"data: {"error":"model crashed"}"#, .serverError),
            (other, #"data: {"error":{"code":503,"message":"busy"}}"#, .overloaded),
            (other, #"data: {"error":{"type":"insufficient_quota","code":"insufficient_quota","message":"You exceeded your current quota"}}"#, .quotaUsedUp),
        ]
        for (endpoint, line, kind) in cases {
            do { _ = try await ask(endpoint, StreamingService([.lines([line])])); XCTFail("no failure") } catch let failure as AIFailure { XCTAssertEqual(failure.kind, kind) }
        }
    }

    /// Stopped by the person: the request ends, and is no failure.
    func testCancellingEndsTheRequest() async throws {
        let box = StreamingService([.endless])
        let endpoint = other
        let task = Task { try await AIService.stream(URLRequest(url: endpoint.url), of: endpoint, open: box.open, used: box.count, text: box.take) }
        while box.pieces.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        task.cancel()
        do { _ = try await task.value; XCTFail("not cancelled") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(box.sent, 1)
    }

    /// Stopped while a failure's words still come: stopped, not failed.
    func testCancellingWhileAFailureIsReadIsNoFailure() async throws {
        let box = StreamingService([.endlessFailure])
        let endpoint = other
        let task = Task { try await AIService.stream(URLRequest(url: endpoint.url), of: endpoint, open: box.open, used: box.count, text: box.take) }
        while box.sent == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        task.cancel()
        do { _ = try await task.value; XCTFail("not cancelled") } catch { XCTAssertTrue(error is CancellationError) }
    }

    private func ask(_ endpoint: AIEndpoint, _ box: StreamingService) async throws -> AIStreamReader.End {
        try await AIService.stream(URLRequest(url: endpoint.url), of: endpoint, open: box.open, used: box.count, text: box.take)
    }
}

/// A made-up service: answers in order, and what it was asked.
final class StreamingService: @unchecked Sendable {
    enum Answer { case status(Int, String), lines([String], then: (any Error)? = nil), endless, endlessFailure }

    private let lock = NSLock()
    private var answers: [Answer]
    private var bodies: [String] = []
    private var got: [String] = []
    private var counted = AIUsage()

    init(_ answers: [Answer]) { self.answers = answers }

    var sent: Int { lock.withLock { bodies.count } }
    var lastBody: String { lock.withLock { bodies.last ?? "" } }
    var pieces: [String] { lock.withLock { got } }
    var usage: AIUsage { lock.withLock { counted } }

    @Sendable func take(_ text: String) { lock.withLock { got.append(text) } }
    @Sendable func count(_ usage: AIUsage) { lock.withLock { counted = usage } }

    @Sendable func open(_ request: URLRequest) async throws -> AIStreamedReply {
        let answer = lock.withLock { () -> Answer in
            bodies.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
            return answers.isEmpty ? .status(500, "") : answers.removeFirst()
        }
        switch answer {
        case .status(let status, let body):
            return AIStreamedReply(status: status, lines: AsyncThrowingStream { $0.yield(body); $0.finish() })
        case .lines(let lines, let error):
            return AIStreamedReply(status: 200, lines: AsyncThrowingStream { stream in
                for line in lines { stream.yield(line) }
                stream.finish(throwing: error)
            })
        case .endlessFailure:
            return AIStreamedReply(status: 500, lines: AsyncThrowingStream { $0.yield("{") })
        case .endless:
            return AIStreamedReply(status: 200, lines: AsyncThrowingStream { $0.yield(#"data: {"choices":[{"delta":{"content":"a"}}]}"#) })
        }
    }
}
