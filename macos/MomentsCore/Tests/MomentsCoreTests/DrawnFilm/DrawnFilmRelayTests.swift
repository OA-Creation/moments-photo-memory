import Foundation
import XCTest
@testable import MomentsCore

/// A drawn film's request over the relay, against the relay's stand-in. Synthetic words and pictures.
final class DrawnFilmRelayTests: XCTestCase {
    private struct NoKey: FilmRelaySigner {
        var deviceID: String
        func signature(for message: Data) throws -> Data { Data() }
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [DrawnFilmRelay.Moment] = []
        var moments: [DrawnFilmRelay.Moment] { lock.withLock { kept } }
        func add(_ moment: DrawnFilmRelay.Moment) { lock.withLock { kept.append(moment) } }
        var job: String? { moments.compactMap { if case .sent(let id) = $0 { id } else { nil } }.first }
    }

    private func picture(_ mark: UInt8) -> DrawnFilmPicture {
        DrawnFilmPicture(cleaning: Data([0xFF, 0xD8, 0xFF, 0xC0, 0, 8, 8, 0, 1, 0, 1, 0, 0xFF, 0xDA, 0, 2, mark, 0xFF, 0xD9]))!
    }

    private var request: DrawnFilmRequest {
        DrawnFilmRequest(system: "rules", turns: [
            .person([.text("chapter"), .picture(picture(1)), .picture(picture(2))]), .model("//# film {}"), .person([.text("look"), .picture(picture(1))]),
        ])
    }

    private func client(_ relay: FilmRelayStandIn, owner: Bool = true) -> FilmRelayClient {
        FilmRelayClient(base: relay.address, signer: NoKey(deviceID: relay.addDevice(name: "test", owner: owner).id), transport: relay.transport)
    }

    func testTheAnswerComesBackAndNothingStays() async throws {
        let relay = FilmRelayStandIn()
        relay.outputs = [.draw: ["answer.txt": Data("//# film 第一次".utf8)]]
        let seen = Seen()
        let client = client(relay)
        let text = try await DrawnFilmRelay(client: client, pause: {}, told: seen.add).ask(request)
        XCTAssertEqual(text, "//# film 第一次")
        XCTAssertEqual(seen.moments.last, .collected)
        XCTAssertEqual(seen.moments.filter { $0 == .session(URL(string: "https://claude.ai/code/standin")!) }.count, 1)
        XCTAssertNotNil(seen.job)
        let left = try await client.jobs()
        XCTAssertEqual(left, [])
    }

    func testThePackageHoldsTheRequestAndNoMore() throws {
        let zip = try XCTUnwrap(FilmZipReader(try DrawnFilmRelay.package(request)))
        XCTAssertEqual(zip.entries.map(\.name), ["system.txt", "talk.md", "picture-1.jpg", "picture-2.jpg"])
        XCTAssertEqual(zip.contents(of: "system.txt"), Data("rules".utf8))
        XCTAssertEqual(zip.contents(of: "picture-2.jpg"), picture(2).jpeg)
        let talk = try XCTUnwrap(zip.contents(of: "talk.md"))
        XCTAssertEqual(String(decoding: talk, as: UTF8.self), """
        ===== USER =====
        chapter
        [picture-1.jpg]
        [picture-2.jpg]
        ===== YOU, EARLIER =====
        //# film {}
        ===== USER =====
        look
        [picture-1.jpg]

        """)
        let many = DrawnFilmRequest(system: "", turns: [.person((0..<13).map { .picture(picture($0)) })])
        XCTAssertThrowsError(try DrawnFilmRelay.package(many))
    }

    func testTheRelayTakesTheWholeBrief() {
        XCTAssertLessThanOrEqual(DrawnFilmRelay.brief.utf16.count, 2_000)
    }

    func testAPartnersDeviceSendsNothing() async throws {
        let relay = FilmRelayStandIn()
        let client = client(relay, owner: false)
        do {
            _ = try await DrawnFilmRelay(client: client, pause: {}).ask(request)
            XCTFail("it was sent")
        } catch let failure as AIFailure { XCTAssertEqual(failure.kind, .forbidden) }
        let jobs = try await client.jobs()
        XCTAssertEqual(jobs, [])
    }

    func testAFailedRunIsToldAndLeavesNothing() async throws {
        let relay = FilmRelayStandIn()
        relay.failNextRun = true
        let client = client(relay)
        do {
            _ = try await DrawnFilmRelay(client: client, pause: {}).ask(request)
            XCTFail("it was answered")
        } catch let failure as AIFailure { XCTAssertEqual(failure.detail, "run-failed") }
        let jobs = try await client.jobs()
        XCTAssertEqual(jobs, [])
        XCTAssertEqual(DrawnFilmRelay.failure(ofJob: "fire-401").kind, .badKey, "a dead trigger token")
    }

    func testARunThatTakesTooLongIsGivenUpAndLeavesNothing() async throws {
        let relay = FilmRelayStandIn()
        let client = client(relay)
        do {
            _ = try await DrawnFilmRelay(client: client, longest: .zero, pause: {}).ask(request)
            XCTFail("it was answered")
        } catch let failure as AIFailure { XCTAssertEqual(failure.kind, .timedOut) }
        let jobs = try await client.jobs()
        XCTAssertEqual(jobs, [])
    }

    func testALostConnectionDoesNotLoseTheAnswer() async throws {
        let relay = FilmRelayStandIn()
        relay.outputs = [.draw: ["answer.txt": Data("film".utf8)]]
        var client = client(relay)
        let failed = Seen()
        let whole = relay.transport
        client.transport = { request in
            let path = request.url?.path ?? ""
            // Each address that is only read fails the first time.
            if request.httpMethod == "GET", path != "/v1/me", !failed.moments.contains(.step(path)) {
                failed.add(.step(path))
                throw URLError(.notConnectedToInternet)
            }
            return try await whole(request)
        }
        let text = try await DrawnFilmRelay(client: client, pause: {}).ask(request)
        XCTAssertEqual(text, "film")
        XCTAssertEqual(failed.moments.count, 2, "the job and its answer")
    }

    func testStoppingTakesTheChapterOffTheRelay() async throws {
        let relay = FilmRelayStandIn()
        let seen = Seen()
        let client = client(relay)
        let asked = request
        let asking = Task { try await DrawnFilmRelay(client: client, pause: { try await Task.sleep(for: .seconds(60)) }, told: seen.add).ask(asked) }
        while seen.job == nil { try await Task.sleep(for: .milliseconds(10)) }
        asking.cancel()
        do {
            _ = try await asking.value
            XCTFail("it went on")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        let jobs = try await client.jobs()
        XCTAssertEqual(jobs, [])
    }
}
