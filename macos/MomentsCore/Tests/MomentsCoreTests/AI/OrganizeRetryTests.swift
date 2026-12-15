import Foundation
import XCTest
@testable import MomentsCore

/// What becomes of words a model couldn't organize (12-05 review, item 5).
final class OrganizeRetryTests: XCTestCase {
    func testOnlyThePersonCanPutRightWhatDoesNotComeRightByItself() {
        for kind in AIFailure.Kind.allCases {
            let failure = AIFailure(kind)
            let plan = OrganizeRetry.plan(for: failure)
            switch kind {
            case .refused:
                XCTAssertEqual(plan, .declined, "\(kind)")
            case .offline, .timedOut, .rateLimited, .periodQuotaExhausted, .serverError, .overloaded:
                XCTAssertEqual(plan, .later, "\(kind)")
            default:
                XCTAssertEqual(plan, .hold, "\(kind)")
            }
        }
        // A key the service turned down waits for the person.
        XCTAssertEqual(OrganizeRetry.plan(for: AIFailure(.badKey, status: 401)), .hold)
        // No network waits for the network.
        XCTAssertEqual(OrganizeRetry.plan(for: AIFailure.network(code: -1009)), .later)
    }

    func testPausesGrowAndKeepToTheWaitTheServiceAskedFor() {
        let busy = AIFailure(.serverError, status: 500)
        XCTAssertEqual(OrganizeRetry.pause(after: busy, tries: 0), 60)
        XCTAssertEqual(OrganizeRetry.pause(after: busy, tries: 1), 60)
        XCTAssertEqual(OrganizeRetry.pause(after: busy, tries: 2), 5 * 60)
        XCTAssertEqual(OrganizeRetry.pause(after: busy, tries: 3), 30 * 60)
        XCTAssertEqual(OrganizeRetry.pause(after: busy, tries: 4), 2 * 3600)
        XCTAssertEqual(OrganizeRetry.pause(after: busy, tries: 9), 2 * 3600)
        // The service's own wait, within a second and an hour.
        XCTAssertEqual(OrganizeRetry.pause(after: AIFailure(.rateLimited, status: 429, retryAfter: 20), tries: 3), 20)
        XCTAssertEqual(OrganizeRetry.pause(after: AIFailure(.rateLimited, status: 429, retryAfter: 0.2), tries: 1), 1)
        XCTAssertEqual(OrganizeRetry.pause(after: AIFailure(.overloaded, status: 529, retryAfter: 86_400), tries: 1), 3600)
        // Rolling plan period quota cools down for at least 5 minutes, even if retryAfter is short.
        XCTAssertEqual(OrganizeRetry.pause(after: AIFailure(.periodQuotaExhausted, status: 429), tries: 1), 300)
        XCTAssertEqual(OrganizeRetry.pause(after: AIFailure(.periodQuotaExhausted, status: 429), tries: 2), 900)
        XCTAssertEqual(OrganizeRetry.pause(after: AIFailure(.periodQuotaExhausted, status: 429, retryAfter: 5), tries: 1), 300)
        XCTAssertEqual(OrganizeRetry.pause(after: AIFailure(.periodQuotaExhausted, status: 429, retryAfter: 600), tries: 1), 600)
    }

    func testTriesWhileOnlyThePersonCanPutItRightSlowDownToEverySixHours() {
        XCTAssertEqual(OrganizeRetry.probeDelay(after: 0), 10 * 60)
        XCTAssertEqual(OrganizeRetry.probeDelay(after: 1), 30 * 60)
        XCTAssertEqual(OrganizeRetry.probeDelay(after: 2), 3600)
        XCTAssertEqual(OrganizeRetry.probeDelay(after: 3), 6 * 3600)
        XCTAssertEqual(OrganizeRetry.probeDelay(after: 40), 6 * 3600)
        XCTAssertEqual(OrganizeRetry.probeDelay(after: -1), 10 * 60)
    }

    func testTheLastFailureKeepsWhyAndWhenButNotTheServicesWords() throws {
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        let failure = AIFailure(.badKey, status: 401, retryAfter: 3, model: "model-x", detail: "Incorrect API key provided: sk-test****0000. Synthetic memory words quoted back.")
        let last = LastOrganizeFailure(failure, at: when)
        XCTAssertEqual(last.failure.kind, .badKey)
        XCTAssertEqual(last.failure.status, 401)
        XCTAssertEqual(last.failure.model, "model-x")
        XCTAssertEqual(last.failure.detail, "")
        XCTAssertNil(last.failure.retryAfter)
        XCTAssertFalse(last.stored.contains("Synthetic"))
        XCTAssertFalse(last.stored.contains("sk-"))

        let read = try XCTUnwrap(LastOrganizeFailure(stored: last.stored))
        XCTAssertEqual(read, last)
        XCTAssertEqual(read.at, when)
        XCTAssertNil(LastOrganizeFailure(stored: nil))
        XCTAssertNil(LastOrganizeFailure(stored: ""))
        XCTAssertNil(LastOrganizeFailure(stored: "not json"))
    }
}
