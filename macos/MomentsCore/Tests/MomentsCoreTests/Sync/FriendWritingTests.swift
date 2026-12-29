import XCTest
@testable import MomentsCore

final class FriendWritingTests: XCTestCase {
    private let starter = "_starter", anna = "_anna", ben = "_ben"

    /// Anna's record after some steps, each by who is named.
    private func annas(_ steps: (FriendWriting.Step, String)...) throws -> FriendWriting {
        try steps.reduce(FriendWriting.admitted()) { record, step in
            try XCTUnwrap(record.after(step.0, by: step.1, writer: anna, starter: starter), "\(step)")
        }
    }

    private func can(_ step: FriendWriting.Step, _ actor: String, _ record: FriendWriting) -> Bool {
        record.after(step, by: actor, writer: anna, starter: starter) != nil
    }

    func testAPostMarksThePeriodUsedAndEditsAndSettlingKeepThat() throws {
        let new = FriendWriting.admitted()
        XCTAssertFalse(new.isUsed)
        XCTAssertFalse(try annas((.settle, anna)).isUsed)
        let used = try XCTUnwrap(new.after(.post, by: anna, writer: anna, starter: starter))
        XCTAssertTrue(used.isUsed)
        XCTAssertEqual(used.period, new.period)
        let settled = try XCTUnwrap(used.after(.settle, by: anna, writer: anna, starter: starter))
        XCTAssertTrue(settled.isUsed)
        XCTAssertEqual(settled.period, new.period)
        XCTAssertEqual(Set([new.mark, used.mark, settled.mark]).count, 3, "Every version differs")
    }

    func testNobodyElseWritesForAPerson() throws {
        let open = FriendWriting.admitted()
        let steps: [FriendWriting.Step] = [.post, .settle, .leave, .remove, .finish, .reopen]
        for step in steps { XCTAssertFalse(can(step, ben, open)) }
        XCTAssertFalse(can(.post, starter, open))
        XCTAssertFalse(can(.settle, starter, open))
        XCTAssertFalse(can(.remove, anna, open))
    }

    func testOnceClosingNothingIsPostedAndThePeriodNeverOpensAgain() throws {
        for actor in [anna, starter] {
            let closing = try annas((.post, anna), (.leave, actor))
            XCTAssertEqual(closing.state, .closing(.left))
            XCTAssertTrue(closing.isUsed)
            for step in [FriendWriting.Step.post, .settle, .leave, .reopen] {
                XCTAssertFalse(can(step, anna, closing))
                XCTAssertFalse(can(step, starter, closing))
            }
        }
    }

    func testWhoLeftMayComeBackInANewPeriod() throws {
        let closed = try annas((.post, anna), (.leave, anna), (.finish, anna))
        XCTAssertEqual(closed.state, .closed(.left))
        for step in [FriendWriting.Step.post, .settle, .leave, .finish] { XCTAssertFalse(can(step, anna, closed)) }
        let back = try XCTUnwrap(closed.after(.reopen, by: anna, writer: anna, starter: starter))
        XCTAssertEqual(back.state, .open)
        XCTAssertNotEqual(back.period, closed.period)
        XCTAssertFalse(back.isUsed)
    }

    /// The second half of a removal may get lost: the person can still write
    /// to the zone, and must not let themselves in again.
    func testOnlyTheStarterLetsARemovedPersonIn() throws {
        let closing = try annas((.remove, starter))
        XCTAssertFalse(can(.finish, anna, closing))
        let direct = try annas((.remove, starter), (.finish, starter))
        let afterLeaving = try annas((.leave, anna), (.finish, anna), (.remove, starter))
        let whileLeaving = try annas((.leave, anna), (.remove, starter), (.finish, starter))
        for closed in [direct, afterLeaving, whileLeaving] {
            XCTAssertEqual(closed.state, .closed(.removed))
            XCTAssertFalse(can(.reopen, anna, closed))
            XCTAssertFalse(can(.remove, starter, closed))
            XCTAssertTrue(can(.reopen, starter, closed))
        }
    }

    func testTheStarterCantLeaveOrRemoveThemselves() {
        let own = FriendWriting.admitted()
        XCTAssertNotNil(own.after(.post, by: starter, writer: starter, starter: starter))
        XCTAssertNil(own.after(.leave, by: starter, writer: starter, starter: starter))
        XCTAssertNil(own.after(.remove, by: starter, writer: starter, starter: starter))
        XCTAssertNil(own.after(.leave, by: starter, writer: starter, starter: FriendWriting.currentUser))
    }

    func testEveryStateIsReadBackExactly() throws {
        let all = try [
            annas(), annas((.post, anna)), annas((.leave, anna)), annas((.remove, starter)),
            annas((.leave, anna), (.finish, anna)), annas((.post, anna), (.remove, starter), (.finish, starter))
        ]
        for record in all { XCTAssertEqual(FriendWriting.read(record.stored), .known(record)) }
        let a = String(repeating: "a", count: 32), b = String(repeating: "b", count: 32)
        guard case .known(let fixed) = FriendWriting.read("1 closing-left \(a) used \(b)") else {
            return XCTFail("The stored form is final")
        }
        XCTAssertEqual(fixed.stored, "1 closing-left \(a) used \(b)")
    }

    func testDamagedAndNewerTextNeverCountsAsOpen() {
        let a = String(repeating: "a", count: 32)
        for bad in ["", " ", "open", "0 open \(a) new \(a)", "1 open \(a) new", "1 open \(a) maybe \(a)",
                    "1 closed \(a) new \(a)", "1 open-left \(a) new \(a)", "1 open \(a) new \(a) x",
                    "1 open \(a.dropLast()) new \(a)", "1 open  \(a) new \(a)", "Porto"] {
            XCTAssertEqual(FriendWriting.read(bad), .damaged, bad)
        }
        XCTAssertEqual(FriendWriting.read("2 whatever"), .newerVersion)
    }
}
