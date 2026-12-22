import XCTest
@testable import Moments

final class ViewerSwipeSpeedTests: XCTestCase {
    private func swipe(step: CGFloat, count: Int) -> ViewerSwipeSpeed {
        var speed = ViewerSwipeSpeed()
        for index in 0..<count { speed.add(step, at: Double(index) / 100) }
        return speed
    }

    func testTheSpeedIsTheDistanceOverTheLastMoments() {
        XCTAssertEqual(swipe(step: -8, count: 20).speed(liftedAt: 0.2), -800, accuracy: 1)
        // It slowed down before it lifted: the early, fast part no longer counts.
        var slowing = swipe(step: 30, count: 10)
        for index in 10..<20 { slowing.add(2, at: Double(index) / 100) }
        XCTAssertEqual(slowing.speed(liftedAt: 0.2), 200, accuracy: 1)
    }

    func testRestingFingersHaveNoSpeed() {
        XCTAssertEqual(swipe(step: 8, count: 20).speed(liftedAt: 0.5), 0)
        XCTAssertEqual(ViewerSwipeSpeed().speed(liftedAt: 0), 0)
    }

    func testATurnLeavesAtTheSpeedOfTheHandAndArrives() throws {
        // Halfway through a 1,000 point page, moving on at 400 points a second.
        let animation = PageSlideAnimation(velocity: 400 / 500, tolerance: 0.001)
        let start: Double = try XCTUnwrap(animation.share(at: 0))
        let soon: Double = try XCTUnwrap(animation.share(at: 0.001))
        XCTAssertEqual(start, 0, accuracy: 1e-9)
        XCTAssertEqual((soon - start) * 500 / 0.001, 400, accuracy: 150)
        XCTAssertNil(animation.share(at: 1), "it never arrives")
        // Moving away first, it drifts on and turns.
        let away = PageSlideAnimation(velocity: -0.8, tolerance: 0.001)
        XCTAssertLessThan(try XCTUnwrap(away.share(at: 0.001)), 0)
        XCTAssertNil(away.share(at: 1))
    }
}
