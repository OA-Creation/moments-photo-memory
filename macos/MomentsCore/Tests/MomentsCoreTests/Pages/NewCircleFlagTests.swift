import XCTest
@testable import MomentsCore

final class NewCircleFlagTests: XCTestCase {
    func testNewGroupsAreNotOfferedUnlessAskedFor() throws {
        let suite = "NewCircleFlagTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(NewCircleFlag.isEnabled(in: defaults))
        defaults.set(true, forKey: NewCircleFlag.defaultsKey)
        XCTAssertTrue(NewCircleFlag.isEnabled(in: defaults))
        defaults.set(false, forKey: NewCircleFlag.defaultsKey)
        XCTAssertFalse(NewCircleFlag.isEnabled(in: defaults))
    }
}
