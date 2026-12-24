@testable import MomentsPhone
import UIKit
import XCTest

/// The debug log of pulls on a full-screen photo (`PhotoPullLog`).
@MainActor
final class PhotoPullLogTests: XCTestCase {
    func testEachTouchStartsANumberedPullAndTheLinesReachTheFile() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "photo-pull-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: file) }
        let log = PhotoPullLog(file: file)

        log.touch(at: CGPoint(x: 200, y: 300), time: 10)
        log.ask("close", pan: UIPanGestureRecognizer(), begins: false, time: 10.25)
        log.touch(at: CGPoint(x: 1, y: 2), time: 20)

        XCTAssertEqual(log.lines.count, 3)
        XCTAssertEqual(log.lines.first, "PULL 1 +0ms touch at=200.00,300.00")
        XCTAssertTrue(log.lines[1].hasPrefix("PULL 1 +250ms ask close begins=false moved="), log.lines[1])
        XCTAssertEqual(log.lines.last, "PULL 2 +0ms touch at=1.00,2.00")
        let written: String = try String(contentsOf: file, encoding: .utf8)
        XCTAssertEqual(written, log.lines.joined(separator: "\n") + "\n")
    }

    func testAFurtherFingerStaysInThePullAndKeepsItsStart() {
        let log = PhotoPullLog(file: nil)
        log.touch(at: CGPoint(x: 200, y: 300), time: 10)
        log.touch(at: CGPoint(x: 50, y: 60), isFurtherFinger: true, time: 10.1)
        log.ask("close", pan: UIPanGestureRecognizer(), begins: false, time: 10.25)

        XCTAssertEqual(log.lines[1], "PULL 1 +100ms further finger at=50.00,60.00")
        XCTAssertTrue(log.lines[2].hasPrefix("PULL 1 +250ms ask close begins=false"), log.lines[2])
    }

    func testNothingIsLoggedUnlessAskedForAtLaunch() {
        XCTAssertNil(PhotoPullLog.shared)
    }
}
