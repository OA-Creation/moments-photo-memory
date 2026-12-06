import XCTest
@testable import MomentsCore

/// The iPhone's synthetic states: each is asked for by name at launch and
/// reads, through the one status rule, as the mock-up state it stands for.
final class DemoScenarioTests: XCTestCase {
    func testEveryScenarioIsAskedForByItsName() {
        for scenario in DemoScenario.allCases {
            XCTAssertEqual(DemoScenario.requested(in: ["app", "-MomentsPhoneScenario", scenario.rawValue]), scenario)
        }
        XCTAssertNil(DemoScenario.requested(in: ["app"]))
        XCTAssertNil(DemoScenario.requested(in: ["app", "-MomentsPhoneScenario"]))
        XCTAssertNil(DemoScenario.requested(in: ["app", "-MomentsPhoneScenario", "nonsense"]))
    }

    func testTheStatesThePlanAsksForAllExist() {
        let names = Set(DemoScenario.allCases.map(\.rawValue))
        XCTAssertEqual(names, ["empty", "threeChapters", "signedOut", "notShared", "joining", "offline", "syncing", "updateNeeded"])
    }

    func testEachScenarioReadsAsItsMockUpState() {
        func read(_ scenario: DemoScenario) -> (PhoneEntry, ChaptersShelfState, [StatusNotice]) {
            let facts = scenario.facts
            return (PhoneStatusRule.entry(facts), PhoneStatusRule.shelf(facts, hasChapters: scenario.hasChapters), PhoneStatusRule.notices(facts))
        }
        XCTAssertTrue(read(.empty) == (.app, .chapters, []))
        XCTAssertTrue(read(.threeChapters) == (.app, .chapters, []))
        XCTAssertEqual(read(.signedOut).0, .signInToICloud)
        XCTAssertTrue(read(.notShared) == (.app, .noSharedChapters, []))
        XCTAssertEqual(read(.joining).1, .joining)
        XCTAssertTrue(read(.offline) == (.app, .chapters, [.offline(unsent: 3)]))
        XCTAssertTrue(read(.syncing) == (.app, .chapters, [.syncing(remaining: DemoScenario.syncingRemaining)]))
        XCTAssertTrue(read(.updateNeeded) == (.app, .chapters, [.updateNeeded]))
    }

    func testOnlyOfflineHasUnsentMemories() {
        for scenario in DemoScenario.allCases {
            XCTAssertEqual(scenario.unsentMemories, scenario == .offline ? 3 : 0, scenario.rawValue)
            XCTAssertEqual(scenario.facts.unsent, scenario.unsentMemories, scenario.rawValue)
        }
    }
}
