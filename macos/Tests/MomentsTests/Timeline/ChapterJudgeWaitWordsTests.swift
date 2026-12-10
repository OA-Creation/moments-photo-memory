import Foundation
import XCTest
@testable import Moments

/// The small line under the chapters page's progress while the service makes
/// every question wait (`ChapterJudgeProgressBanner.waitWords`).
final class ChapterJudgeWaitWordsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func words(in seconds: TimeInterval, refused: Bool = false) -> String? {
        ChapterJudgeProgressBanner.waitWords(until: now.addingTimeInterval(seconds), refusedAtOneLane: refused, now: now)
    }

    func testTheLineCountsWholeSecondsRoundedUp() {
        let thirteen: Int = 13
        let slowDown: String = String(localized: "The service asked to slow down. Continuing in \(thirteen) seconds.")
        XCTAssertEqual(words(in: 12.2), slowDown)
        XCTAssertEqual(words(in: 13), slowDown)
        let one: Int = 1
        let lastSecond: String = String(localized: "The service asked to slow down. Continuing in \(one) seconds.")
        XCTAssertEqual(words(in: 0.1), lastSecond)
    }

    func testRefusedEvenOneAtATimeItSaysTooManyRequests() {
        let thirty: Int = 30
        let refused: String = String(localized: "Too many requests too quickly. Trying again in \(thirty) seconds.")
        XCTAssertEqual(words(in: 30, refused: true), refused)
        XCTAssertNotEqual(words(in: 30, refused: false), refused)
    }

    func testTheLineGoesOnceTheWaitIsOver() {
        XCTAssertNil(words(in: 0))
        XCTAssertNil(words(in: -5))
        XCTAssertNil(words(in: 0, refused: true))
    }
}
