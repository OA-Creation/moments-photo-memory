import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MomentsCore

/// A service that sends a request on to another address gets nothing passed
/// along: not the key, not the words. Both addresses are
/// the test's own, on this computer's loopback; keys and words are made up.
final class DirectSessionTests: XCTestCase {
    private static let redirects = [301, 302, 303, 307, 308]
    private static let words = "Synthetic words."
    private static let direct = DirectSession.session(configuration: .ephemeral)

    private func servers(_ status: Int) throws -> (service: LoopbackServer, elsewhere: LoopbackServer) {
        let elsewhere = try LoopbackServer { _ in "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}" }
        let place = "http://127.0.0.1:\(elsewhere.port)/elsewhere"
        let service = try LoopbackServer { _ in "HTTP/1.1 \(status) Moved\r\nLocation: \(place)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" }
        return (service, elsewhere)
    }

    /// What this guards against, and that the test would see it: the
    /// system's own session does go to the other address.
    func testTheSystemsOwnSessionFollows() async throws {
        let (service, elsewhere) = try servers(307)
        defer { service.stop(); elsewhere.stop() }
        var request = URLRequest(url: service.url("/v1/chat/completions"))
        request.httpMethod = "POST"
        request.setValue("Bearer test-key-1111", forHTTPHeaderField: "Authorization")
        request.setValue("test-key-1111", forHTTPHeaderField: "x-api-key")
        request.httpBody = Data(Self.words.utf8)
        _ = try await URLSession(configuration: .ephemeral).data(for: request)
        let arrived = try XCTUnwrap(elsewhere.requests.first)
        // Printed for the record: systems differ in what they take along.
        print("redirect took along: authorization \(arrived.contains("Bearer test-key-1111")), x-api-key \(arrived.lowercased().contains("x-api-key: test-key-1111")), words \(arrived.contains(Self.words))")
    }

    func testAQuestionToAModelStaysWithItsService() async throws {
        for status in Self.redirects {
            let (service, elsewhere) = try servers(status)
            defer { service.stop(); elsewhere.stop() }
            for style in [AIEndpoint.Style.openAICompatible, .anthropic] {
                let endpoint = AIEndpoint(style: style, url: service.url("/v1/chat/completions"), apiKey: "test-key-1111", model: "m")
                let question = AIQuestion(system: "Synthetic.", user: Self.words, maxTokens: 10, timeout: 10)
                do {
                    _ = try await AIService.ask(question, of: endpoint) { try await Self.direct.data(for: $0) }
                    XCTFail("\(status) was answered")
                } catch {
                    XCTAssertEqual(try AIFailure.reading(error).kind, .cannotConnect, "\(status)")
                }
            }
            XCTAssertTrue(service.requests.contains { $0.contains(Self.words) }, "\(status) never asked the service")
            XCTAssertEqual(elsewhere.requests, [], "\(status)")
        }
    }

    func testTheModelListStaysWithItsServiceToo() async throws {
        for status in Self.redirects {
            let (service, elsewhere) = try servers(status)
            defer { service.stop(); elsewhere.stop() }
            do {
                _ = try await AIModelListFetcher.fetch(baseURL: service.url("/v1").absoluteString, apiKey: "test-key-1111") {
                    try await Self.direct.data(for: $0)
                }
                XCTFail("\(status) was answered")
            } catch {
                XCTAssertEqual(try AIFailure.reading(error).kind, .cannotConnect, "\(status)")
            }
            XCTAssertEqual(service.requests.count, 1, "\(status)")
            XCTAssertEqual(elsewhere.requests, [], "\(status)")
        }
    }
}
