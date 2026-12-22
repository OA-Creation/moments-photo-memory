import XCTest
@testable import MomentsCore

/// A page slide goes on at the speed of the hand (maple 2026-12-22). It used
/// to leave at about 5.4 page widths a second however slow the hand was.
final class PageSlideSettleTests: XCTestCase {
    /// The speed over the first thousandth of a second, in page widths.
    private func firstSpeed(_ settle: PageSlideSettle) -> Double {
        (settle.progress(at: 0.001) - settle.progress(at: 0)) / 0.001
    }

    private func settledAfter(_ settle: PageSlideSettle, tolerance: Double = 1.0 / 402) -> Double {
        var time: Double = 0
        while !settle.isSettled(at: time, tolerance: tolerance), time < 5 { time += 1.0 / 240 }
        return time
    }

    func testItLeavesAtTheSpeedOfTheHand() {
        for speed in [0.0, 0.2, 0.5, 1, 2, 4, 8, 15] {
            let on = PageSlideSettle(start: 0.5, velocity: speed, finishes: true, platform: .phone)
            XCTAssertEqual(on.progress(at: 0), 0.5, accuracy: 1e-9)
            XCTAssertEqual(firstSpeed(on), speed, accuracy: 0.1 + speed * 0.03, "going on at \(speed)")
            let back = PageSlideSettle(start: 0.5, velocity: -speed, finishes: false, platform: .phone)
            XCTAssertEqual(firstSpeed(back), -speed, accuracy: 0.1 + speed * 0.03, "going back at \(speed)")
        }
    }

    func testAHandStillMovingTheOtherWayTurnsWithoutAJump() {
        // Let go past the threshold while drifting back: it drifts on, turns and finishes.
        let settle = PageSlideSettle(start: 0.4, velocity: -0.9, finishes: true, platform: .phone)
        XCTAssertLessThan(settle.progress(at: 0.004), 0.4)
        XCTAssertEqual(settle.progress(at: 2), 1, accuracy: 1e-6)
        var last: Double = settle.progress(at: 0)
        for frame in 1...120 {
            let next: Double = settle.progress(at: Double(frame) / 120)
            XCTAssertLessThan(abs(next - last), 0.04, "a jump at frame \(frame)")
            last = next
        }
    }

    func testItNeverRunsPastTheEndNorStopsShort() {
        for start in stride(from: 0.05, through: 0.95, by: 0.15) {
            for speed in [0.0, 1, 3, 10, 30] {
                let settle = PageSlideSettle(start: start, velocity: speed, finishes: true, platform: .phone)
                var last: Double = start
                for frame in 1...240 {
                    let next: Double = settle.progress(at: Double(frame) / 240)
                    XCTAssertGreaterThanOrEqual(next, last, "start \(start), speed \(speed)")
                    last = next
                }
                // It eases into the end instead of hitting it.
                let end: Double = settledAfter(settle)
                XCTAssertLessThan(settle.progress(at: end / 2), 1)
                XCTAssertLessThan(end, 0.5, "start \(start), speed \(speed)")
            }
        }
    }

    func testAFasterHandArrivesSooner() {
        let slow = PageSlideSettle(start: 0.4, velocity: 0.5, finishes: true, platform: .phone)
        let fast = PageSlideSettle(start: 0.4, velocity: 6, finishes: true, platform: .phone)
        XCTAssertLessThan(fast.progress(at: 0), 1)
        XCTAssertGreaterThan(fast.progress(at: 0.1), slow.progress(at: 0.1))
        XCTAssertLessThanOrEqual(settledAfter(fast), settledAfter(slow))
    }

    func testNothingLeftOrNonsenseSettles() {
        XCTAssertTrue(PageSlideSettle(start: 1, velocity: 0, finishes: true, platform: .phone).isSettled(at: 0, tolerance: 0.001))
        XCTAssertTrue(PageSlideSettle(start: 0, velocity: -9, finishes: false, platform: .phone).isSettled(at: 0, tolerance: 0.001))
        let odd = PageSlideSettle(start: .nan, velocity: .infinity, finishes: true, platform: .phone)
        XCTAssertEqual(odd.progress(at: 3), 1, accuracy: 1e-6)
        // Let go right at the start while the hand still moves on: it is not at rest yet.
        XCTAssertFalse(PageSlideSettle(start: 0, velocity: 1, finishes: false, platform: .phone).isSettled(at: 0, tolerance: 0.001))
    }
}
