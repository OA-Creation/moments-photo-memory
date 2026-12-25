import MomentsCore
import XCTest
@testable import MomentsPhone

/// What the pages for sharing with chosen people show and do, on made-up people.
@MainActor
final class PeopleSharingPagesTests: XCTestCase {
    private func person(_ id: SharedPerson.ID, _ state: SharedPerson.State = .joined, trips: Set<String> = [], sync: SharedPerson.Sync? = .init()) -> SharedPerson {
        SharedPerson(id: id, state: state, tripIDs: trips, sync: sync)
    }

    func testTodaysPagesStayWhileTheFeatureIsOffAndNobodyElseIsThere() {
        XCTAssertFalse(PeopleSharingText.showsPeople(nil))
        let sharing = FakePeopleSharing()
        sharing.canInvite = false
        XCTAssertFalse(PeopleSharingText.showsPeople(sharing))
        sharing.people = [person(.first)]
        XCTAssertFalse(PeopleSharingText.showsPeople(sharing))
        // Somebody who has access is always listed, so they can be stopped.
        sharing.people.append(person(.guest("a")))
        XCTAssertTrue(PeopleSharingText.showsPeople(sharing))
        sharing.people = []
        sharing.canInvite = true
        XCTAssertTrue(PeopleSharingText.showsPeople(sharing))
    }

    func testTheLineUnderAPerson() {
        XCTAssertEqual(PeopleSharingText.line(for: person(.first, trips: ["a", "b"])), "2 shared chapters · Up to date")
        XCTAssertEqual(PeopleSharingText.line(for: person(.first, trips: ["a"]), showsSync: false), "1 shared chapter")
        XCTAssertEqual(PeopleSharingText.line(for: person(.first, trips: ["a"], sync: nil)), "1 shared chapter")
        XCTAssertEqual(PeopleSharingText.line(for: person(.guest("a"), .left, trips: ["a"])), "Left the share")
        XCTAssertEqual(PeopleSharingText.syncLine(.init(isSyncing: true, pendingCount: 3)), "Syncing…")
        XCTAssertEqual(PeopleSharingText.syncLine(.init(pendingCount: 3, trouble: .offline)), "No connection")
        XCTAssertEqual(PeopleSharingText.waitingLine(chapterNames: ["Kyoto"], count: 1), "Kyoto")
        // A chapter this phone does not hold yet: the number, not half the names.
        XCTAssertEqual(PeopleSharingText.waitingLine(chapterNames: ["Kyoto"], count: 2), "2 shared chapters")
    }

    func testOnlyTodaysPartnerHasTheTypedName() {
        XCTAssertEqual(PeopleSharingText.name(of: person(.first), partnerName: "Lu"), "Lu")
        XCTAssertEqual(PeopleSharingText.name(of: person(.guest("a")), partnerName: "Lu"), "Partner")
    }

    func testTheQuestionsNameThePersonTheChapterAndWhoStillSeesIt() {
        let one = PeopleSharingText.unshareQuestion(name: "Mum", chapter: "Kyoto", others: ["Lu", "Lu", "Mum"])
        XCTAssertEqual(one.title, "Stop sharing “Kyoto” with Mum?")
        XCTAssertEqual(one.message, "This chapter disappears from Mum’s devices. What Mum wrote stays with you. Lu can still see it.")
        XCTAssertEqual(one.confirm, "Stop sharing with Mum")
        let rest = "What Mum wrote stays with you, and your photos and memories are not deleted. To share again, send a new link."
        XCTAssertEqual(PeopleSharingText.stopQuestion(name: "Mum", count: 3).message, "All 3 chapters disappear from Mum’s devices. \(rest)")
        XCTAssertEqual(PeopleSharingText.stopQuestion(name: "Mum", count: 1).message, "1 chapter disappears from Mum’s devices. \(rest)")
        XCTAssertEqual(PeopleSharingText.stopQuestion(name: "Mum", count: 0).message, rest)
        XCTAssertEqual(PeopleSharingText.stopQuestion(name: "Mum", count: 3).confirm, "Stop sharing with Mum")
    }

    func testWhoIsOfferedALink() {
        let first = [person(.first)]
        XCTAssertFalse(PeopleSharingText.isOffered(.kind(.me), people: []))
        XCTAssertTrue(PeopleSharingText.isOffered(.kind(.partner), people: []))
        XCTAssertFalse(PeopleSharingText.isOffered(.kind(.partner), people: first))
        XCTAssertTrue(PeopleSharingText.isOffered(.kind(.partner), people: [person(.first, .left)]))
        XCTAssertTrue(PeopleSharingText.isOffered(.kind(.mother), people: first))
        XCTAssertTrue(PeopleSharingText.isOffered(nil, people: first))
    }

    func testASecondTapOnAFaceHandsOutTheSameLink() async {
        let sharing = FakePeopleSharing()
        let steps = PeopleSharingSteps()
        let step = PeopleSharingSteps.Step.link(tripIDs: ["a"], localPersonID: "zhe")
        await steps.run(step, with: sharing)
        let link: SharingLink? = steps.link
        XCTAssertNotNil(link)
        await steps.run(step, with: sharing)
        XCTAssertEqual(steps.link, link)
        XCTAssertEqual(sharing.people.count, 1)
        // That link does not have other chapters.
        await steps.run(.link(tripIDs: ["b"], localPersonID: "zhe"), with: sharing)
        XCTAssertNotEqual(steps.link, link)
        XCTAssertEqual(sharing.people.count, 2)
        await steps.run(step, with: sharing)
        XCTAssertEqual(steps.link, link)
        // Once somebody used it, the next one needs a link of their own.
        if let link { sharing.opened(link.person, accountID: "_a") }
        await steps.run(step, with: sharing)
        XCTAssertNotEqual(steps.link, link)
        XCTAssertEqual(sharing.people.count, 3)
    }

    func testOfflineKeepsTheStepAndTryingAgainDoesIt() async {
        let sharing = FakePeopleSharing(people: [person(.guest("a"))])
        let steps = PeopleSharingSteps()
        sharing.problem = .offline
        let done: Bool = await steps.run(.link(tripIDs: ["a"], localPersonID: nil), with: sharing)
        XCTAssertFalse(done)
        XCTAssertEqual(steps.problem, "You’re offline, so there is no link yet. Try again once you’re online.")
        XCTAssertNil(steps.link)
        XCTAssertEqual(sharing.people.count, 1)
        sharing.problem = nil
        await steps.tryAgain(with: sharing)
        XCTAssertNil(steps.problem)
        XCTAssertNotNil(steps.link)

        sharing.problem = .offline
        await steps.run(.stop(.guest("a")), with: sharing)
        XCTAssertEqual(steps.problem, "You need to be online to stop sharing")
        XCTAssertEqual(sharing.people.count, 2)
    }

    func testLeavingCanSendFirstAndSaysWhatStayed() async {
        let sharing = FakePeopleSharing(people: [SharedPerson(id: .host("a"), state: .joined, isMine: false)])
        sharing.unsent = 2
        let steps = PeopleSharingSteps()
        await steps.run(.leave(.host("a"), sendingFirst: true), with: sharing)
        XCTAssertEqual(steps.problem, "2 changes haven't been sent yet")
        XCTAssertEqual(sharing.people.count, 1)
        await steps.run(.leave(.host("a"), sendingFirst: false), with: sharing)
        XCTAssertTrue(sharing.people.isEmpty)
    }

    func testAChangeMeanwhileSaysNothing() async {
        let steps = PeopleSharingSteps()
        let done: Bool = await steps.run(.withdraw(.guest("gone")), with: FakePeopleSharing())
        XCTAssertFalse(done)
        XCTAssertNil(steps.problem)
        XCTAssertNil(steps.failed)
    }
}
