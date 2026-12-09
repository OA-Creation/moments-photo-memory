import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// Questions to a cloud model go through `AIThrottle` (the 12-06
/// throttling plan): words kept from failed tries and chapter covers are
/// background work, which waits out a slow-down and goes again; words a
/// person just wrote are never held back or sent twice. Each test has a
/// throttle of its own on a clock its waits move, so nothing sleeps and
/// the app's shared throttle is left alone.
final class AIThrottleWiringTests: XCTestCase {
    private static let endpoint = AIEndpoint.anthropic(apiKey: "k", model: "claude-test")
    private static let note = #"{"placeName":"","placeDescription":"","memory":"We sat by the river.","memoryScope":"photo"}"#

    // MARK: Words on a photo

    func testKeptWordsWaitOutASlowDownAndGoAgain() async throws {
        let calls = Calls()
        var organizer = CloudOrganizer(endpoint: .success(Self.endpoint))
        organizer.throttle = Self.throttle()
        organizer.send = { (_: URLRequest) async throws -> (Data, URLResponse) in
            calls.next() == 1 ? Self.slowDown(seconds: 3) : Self.answer(Self.note)
        }
        let result = try await organizer.organize(NoteOrganizerContext(noteText: "x"), for: .background)
        XCTAssertEqual(result.memory, "We sat by the river.")
        XCTAssertEqual(calls.total, 2, "The words went once more after the wait, and only once")
    }

    func testWordsJustWrittenAreNeitherHeldBackNorSentTwice() async throws {
        let calls = Calls()
        var organizer = CloudOrganizer(endpoint: .success(Self.endpoint))
        organizer.throttle = Self.throttle()
        organizer.send = { (_: URLRequest) async throws -> (Data, URLResponse) in
            calls.next() == 1 ? Self.slowDown(seconds: 30) : Self.answer(Self.note)
        }
        do {
            _ = try await organizer.organize(NoteOrganizerContext(noteText: "x"))
            XCTFail("A slow-down came back as an answer")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .rateLimited)
        }
        XCTAssertEqual(calls.total, 1, "The throttle sent the person's words again")
        // The service asked for 30 seconds; the next words a person writes
        // still go at once.
        let result = try await organizer.organize(NoteOrganizerContext(noteText: "y"))
        XCTAssertEqual(result.memory, "We sat by the river.")
        XCTAssertEqual(calls.total, 2)
    }

    // MARK: Chapter covers

    func testACoverQuestionWaitsOutABusyServiceAndGoesAgain() async throws {
        let calls = Calls()
        let text = try await ChapterCoverAI.send(
            CoverPrompt.make(photoCount: 2, memories: []),
            jpegs: [Data([1, 2, 3]), Data([4, 5, 6])],
            to: Self.endpoint,
            throttle: Self.throttle()
        ) { (_: URLRequest) async throws -> (Data, URLResponse) in
            calls.next() == 1
                ? Self.reply(529, #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#)
                : Self.answer("2")
        }
        XCTAssertEqual(text, "2")
        XCTAssertEqual(calls.total, 2)
    }

    func testACoverAnswerWithNoChoiceIsNotAskedAgain() async throws {
        let calls = Calls()
        let text = try await ChapterCoverAI.send(
            CoverPrompt.make(photoCount: 2, memories: []),
            jpegs: [Data([1, 2, 3]), Data([4, 5, 6])],
            to: Self.endpoint,
            throttle: Self.throttle()
        ) { (_: URLRequest) async throws -> (Data, URLResponse) in
            calls.next()
            return Self.reply(200, #"{"content":[],"stop_reason":"end_turn"}"#)
        }
        XCTAssertEqual(text, "", "The device's pick stands")
        XCTAssertEqual(calls.total, 1, "Every question carries the thumbnails: one with no choice in its answer is not sent again")
    }

    // MARK: Helpers

    /// A throttle whose waits only move its own clock.
    private static func throttle() -> AIThrottle {
        let clock = StillClock()
        return AIThrottle(
            now: { () -> Date in clock.now },
            sleep: { (seconds: TimeInterval) async throws -> Void in
                clock.pass(seconds)
                await Task.yield()
            }
        )
    }

    private static func answer(_ text: String) -> (Data, URLResponse) {
        let content: [[String: Any]] = [["type": "text", "text": text]]
        let body: [String: Any] = ["content": content, "stop_reason": "end_turn"]
        let data: Data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        return reply(200, String(decoding: data, as: UTF8.self))
    }

    private static func slowDown(seconds: Int) -> (Data, URLResponse) {
        reply(429, #"{"type":"error","error":{"type":"rate_limit_error","message":"Number of requests has exceeded your rate limit."}}"#,
              headers: ["retry-after": "\(seconds)"])
    }

    private static func reply(_ status: Int, _ body: String, headers: [String: String] = [:]) -> (Data, URLResponse) {
        var fields: [String: String] = headers
        fields["content-type"] = "application/json"
        let url: URL = URL(string: "https://api.anthropic.com/v1/messages")!
        let response: HTTPURLResponse = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields)!
        return (Data(body.utf8), response)
    }
}

/// A clock that moves only when told.
private final class StillClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return time
    }

    func pass(_ seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        time = time.addingTimeInterval(max(0, seconds))
    }
}

/// Counts the requests a test's service got.
private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    @discardableResult
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }

    var total: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
