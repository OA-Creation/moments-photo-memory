import Foundation
import MomentsCore
import Network
import XCTest
@testable import Moments

/// A busy service may hold a question while it sends blank lines (DeepSeek
/// does, for up to ten minutes): the connections the app asks through
/// (`AIConnection`) count only time without a byte, so the lines keep a
/// question alive past the silence it may take (a minute for a chapter's
/// kind), and a service silent for that long is given up on. Scaled down
/// here: two seconds of silence allowed, a blank line every half second,
/// the answer after five. The service is the test's own, on this Mac's
/// loopback address; the key is made up.
final class AIConnectionTests: XCTestCase {
    private func ask(_ service: SlowService) async throws -> String {
        let endpoint = AIEndpoint(style: .openAICompatible, url: URL(string: "http://127.0.0.1:\(service.port)/v1/chat/completions")!, apiKey: "test-key-1111", model: "busy")
        let question = AIQuestion(system: "Synthetic instructions.", user: "Synthetic question.", maxTokens: 10, timeout: 2)
        let session: URLSession = AIConnection.session(silence: 2, whole: 30)
        return try await AIService.ask(question, of: endpoint) { (request: URLRequest) async throws -> (Data, URLResponse) in
            try await session.data(for: request)
        }
    }

    func testBlankLinesFromABusyServiceKeepTheQuestionAlive() async throws {
        let service = SlowService(lineEvery: 0.5, answerAfter: 5)
        try service.start()
        defer { service.stop() }
        let started = Date()
        let answer = try await ask(service)
        XCTAssertEqual(answer, "Synthetic answer.")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 4.5, "answered before the service did")
    }

    func testAServiceSilentLongerThanAllowedIsGivenUpOn() async throws {
        let service = SlowService(lineEvery: nil, answerAfter: 5)
        try service.start()
        defer { service.stop() }
        do {
            let answer = try await ask(service)
            XCTFail("Answered after a silence longer than allowed: \(answer)")
        } catch {
            XCTAssertEqual(try AIFailure.reading(error).kind, .timedOut)
        }
    }
}

/// An OpenAI-compatible chat service on the loopback address that answers
/// slowly: its head at once, then a blank line every `lineEvery` seconds
/// (none when nil), and the answer after `answerAfter` seconds.
private final class SlowService: @unchecked Sendable {
    private enum Failure: Error { case notListening }

    private let lineEvery: TimeInterval?
    private let answerAfter: TimeInterval
    private let queue = DispatchQueue(label: "moments.tests.slow-ai")
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private(set) var port: UInt16 = 0

    init(lineEvery: TimeInterval?, answerAfter: TimeInterval) {
        self.lineEvery = lineEvery
        self.answerAfter = answerAfter
    }

    func start() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { (state: NWListener.State) in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] (connection: NWConnection) in self?.serve(connection) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 10)
        guard let port = listener.port?.rawValue, port != 0 else { throw Failure.notListening }
        self.listener = listener
        self.port = port
    }

    func stop() {
        queue.sync {
            for connection in connections { connection.cancel() }
            connections = []
        }
        listener?.cancel()
    }

    /// On the service's queue: the question is read and left aside, as the
    /// answer is the same whatever it asks.
    private func serve(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] (_: Data?, _: NWConnection.ContentContext?, _: Bool, _: NWError?) in
            self?.answer(on: connection)
        }
    }

    private func answer(on connection: NWConnection) {
        // No length: the answer ends when the connection closes.
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { (_: NWError?) in })
        if let lineEvery {
            var at = lineEvery
            while at < answerAfter {
                queue.asyncAfter(deadline: .now() + at) {
                    connection.send(content: Data("\n".utf8), completion: .contentProcessed { (_: NWError?) in })
                }
                at += lineEvery
            }
        }
        queue.asyncAfter(deadline: .now() + answerAfter) {
            let body = #"{"id":"chatcmpl-fake","object":"chat.completion","model":"busy","choices":[{"index":0,"message":{"role":"assistant","content":"Synthetic answer."},"finish_reason":"stop"}]}"#
            connection.send(content: Data(body.utf8), isComplete: true, completion: .contentProcessed { (_: NWError?) in connection.cancel() })
        }
    }
}
