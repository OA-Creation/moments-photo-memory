import MomentsCore
import XCTest
@testable import MomentsPhone

/// What the pages for sharing with chosen people show and do, on made-up people.
@MainActor
final class PeopleSharingPagesTests: XCTestCase {
    private func person(_ id: SharedPerson.ID, _ state: SharedPerson.State = .joined, trips: Set<String> = [], sync: SharedPerson.Sync? = .init()) -> SharedPerson {
        SharedPerson(id: id, state: state, tripIDs: trips, since: Date(timeIntervalSince1970: 1_790_000_000), sync: sync)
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
        XCTAssertEqual(PeopleSharingText.syncLine(.init(hasSynced: false)), "Waiting for the first sync")
        XCTAssertEqual(PeopleSharingText.waitingLine(chapterNames: ["Kyoto"], count: 1), "Kyoto")
        // A chapter this phone does not hold yet: the number, not half the names.
        XCTAssertEqual(PeopleSharingText.waitingLine(chapterNames: ["Kyoto"], count: 2), "2 shared chapters")
    }

    func testChaptersThatAreNotKnownAreNotCountedAndSharingSaysThatItWaits() {
        let guest = SharedPerson(id: .guest("a"), state: .joined, knowsTrips: false, sync: .init())
        XCTAssertEqual(PeopleSharingText.line(for: guest), "")
        let sharing = FakePeopleSharing(people: [person(.first)])
        XCTAssertNil(PeopleSharingText.waitingForLedger(sharing))
        sharing.people.append(guest)
        XCTAssertEqual(PeopleSharingText.waitingForLedger(sharing), "Sharing is paused until Moments can read who you share with. It continues by itself.")
    }

    func testTheSettingsRowSaysWhatTheListOfPeopleSays() {
        func row(_ people: [SharedPerson], sharing: SyncStatusFacts.Sharing = .none) -> PhoneSettingsRule.Presentation {
            let facts = SyncStatusFacts(account: .signedIn, sharing: sharing, isOnline: true)
            let today = PhoneSettingsRule.presentation(.init(facts: facts, sharedChapterCount: 3, partnerName: "Lu"))
            return today.counting(people, partnerName: "Lu")
        }
        func says(_ row: PhoneSettingsRule.Presentation, _ heading: PhoneSettingsRule.PartnerHeading, _ subtitle: PhoneSettingsRule.PartnerSubtitle, _ badge: PhoneSettingsRule.PartnerBadge, line: UInt = #line) {
            XCTAssertEqual(row.partnerHeading, heading, line: line)
            XCTAssertEqual(row.partnerSubtitle, subtitle, line: line)
            XCTAssertEqual(row.partnerBadge, badge, line: line)
        }
        let guest = person(.guest("a"), trips: ["b", "c"])
        let waiting = person(.guest("w"), .waiting, trips: ["d"])
        // Nobody in today's share, but others are there.
        says(row([guest]), .partner(name: "Partner"), .sharedChapters(2), .joined)
        says(row([waiting]), .invitationSent, .sharedChapters(1), .waiting)
        // A chapter two people have counts once; an open link is not a person.
        says(row([person(.first, trips: ["a", "b"]), guest, waiting], sharing: .joined), .partner(name: "Lu and Partner"), .sharedChapters(3), .joined)
        // They left: no invitation is out, whatever today's share says.
        says(row([person(.first, .left, trips: ["a"])], sharing: .invited), .partner(name: "Lu"), .none, .none)
        says(row([]), .noSharedChapters, .none, .none)
        // Being withdrawn, nobody came; being stopped, they are still there.
        var closing = person(.guest("c"), .closing, trips: ["d"])
        says(row([closing]), .invitationSent, .sharedChapters(1), .waiting)
        // Their chapter is not on this phone: no number, but still nobody came.
        let notHere = PhoneSettingsRule.presentation(.init(facts: SyncStatusFacts(account: .signedIn, isOnline: true), sharedChapterCount: 0))
            .counting([closing], partnerName: "Lu") { (person: SharedPerson) -> SharedPerson in
                var person = person
                person.knowsTrips = false
                return person
            }
        says(notHere, .invitationSent, .none, .waiting)
        // Their ledger can't be read: somebody may be in.
        closing.knowsTrips = false
        says(row([closing]), .partner(name: "Partner"), .none, .joined)
        closing.knowsTrips = true
        closing.accountID = "_c"
        says(row([closing, waiting]), .partner(name: "Partner"), .sharedChapters(1), .joined)
        let unknown = SharedPerson(id: .guest("u"), state: .joined, knowsTrips: false)
        says(row([guest, unknown]), .partner(name: "Partner"), .none, .joined)
    }

    func testOnlyTodaysPartnerHasTheTypedName() {
        XCTAssertEqual(PeopleSharingText.name(of: person(.first), partnerName: "Lu"), "Lu")
        XCTAssertEqual(PeopleSharingText.name(of: person(.guest("a")), partnerName: "Lu"), "Partner")
    }

    func testWhoeverTakesTheFirstLinkIsNotCalledThePartner() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "PeopleSharingPagesTests"))
        defaults.removePersistentDomain(forName: "PeopleSharingPagesTests")
        defer { defaults.removePersistentDomain(forName: "PeopleSharingPagesTests") }
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        var first = SharedPerson(id: .first, state: .joined, since: since)
        XCTAssertFalse(PartnerShare.isPartner(first, defaults: defaults))
        XCTAssertEqual(PeopleSharingText.name(of: first, partnerName: "Lu"), "Partner")
        XCTAssertTrue(PeopleSharingText.isOffered(.kind(.partner), people: [first]), "the real partner still needs a link")
        PartnerShare.note(first, isPartner: true, defaults: defaults)
        XCTAssertTrue(PartnerShare.isPartner(first, defaults: defaults))
        // The next share is somebody else's until it is known.
        first.since = since.addingTimeInterval(60)
        XCTAssertFalse(PartnerShare.isPartner(first, defaults: defaults))
        PartnerShare.note(first, isPartner: false, defaults: defaults)
        first.since = since
        XCTAssertFalse(PartnerShare.isPartner(first, defaults: defaults))
        first.since = nil
        XCTAssertFalse(PartnerShare.isPartner(first, defaults: defaults))
    }

    func testARememberedLinkIsNotHandedOutOnceItIsAnotherOne() async {
        let sharing = FakePeopleSharing()
        let steps = PeopleSharingSteps(links: LinksMade())
        let step = PeopleSharingSteps.Step.link(tripIDs: ["a"], localPersonID: "zhe")
        await steps.run(step, with: sharing)
        sharing.people[0].tripIDs = ["b"]
        await steps.run(step, with: sharing)
        XCTAssertEqual(sharing.people.count, 2, "the first link opens another chapter now")
        sharing.people[1].since = Date(timeIntervalSince1970: 1_800_000_000)
        await steps.run(step, with: sharing)
        XCTAssertEqual(sharing.people.count, 3, "another share under the same person")
    }

    func testALinkForSomebodyElseIsTakenBackWhenThePageIsGone() async {
        let sharing = FakePeopleSharing()
        let steps = PeopleSharingSteps(links: LinksMade())
        steps.isPageShown = false
        await steps.run(.link(tripIDs: ["a"], localPersonID: nil), with: sharing)
        XCTAssertNil(steps.link)
        XCTAssertTrue(sharing.people.isEmpty)
        await steps.run(.link(tripIDs: ["a"], localPersonID: "zhe"), with: sharing)
        XCTAssertNil(steps.link)
        XCTAssertEqual(sharing.people.count, 1, "one for a face is handed out when it is tapped again")

        sharing.people = [person(.guest("left"), .left)]
        await steps.run(.newLink(.guest("left")), with: sharing)
        XCTAssertNil(steps.link)
        XCTAssertFalse(sharing.people.contains { (person: SharedPerson) -> Bool in person.state == .waiting })
    }

    func testALinkReadyWhileThePageClosesIsTakenBackUnlessItWasHandedOut() async {
        let sharing = FakePeopleSharing()
        let steps = PeopleSharingSteps(links: LinksMade())
        let step = PeopleSharingSteps.Step.link(tripIDs: ["a"], localPersonID: nil)
        await steps.run(step, with: sharing)
        await steps.closePage(with: sharing)
        XCTAssertNil(steps.link)
        XCTAssertTrue(sharing.people.isEmpty)
        steps.isPageShown = true
        await steps.run(step, with: sharing)
        steps.isLinkHandedOut = true
        await steps.closePage(with: sharing)
        XCTAssertEqual(sharing.people.count, 1, "a link that may have been sent goes on working")
    }

    func testWhenOneChoiceIsNotKeptTheOthersAreUndone() async {
        let sharing = RefusingPeopleSharing(person(.guest("a"), trips: ["had"]))
        sharing.people.append(person(.guest("b")))
        sharing.refusesAfter = 2
        let steps = PeopleSharingSteps(links: LinksMade())
        let before: [SharedPerson] = sharing.people
        await steps.run(.chapters(["had", "new"], shared: true, with: [.guest("a"), .guest("b")]), with: sharing)
        XCTAssertEqual(steps.problem, "That didn’t work. Nothing has changed. Try again in a moment.")
        XCTAssertEqual(sharing.people, before)
        await steps.tryAgain(with: sharing)
        XCTAssertEqual(sharing.people.map(\.tripIDs), [["had", "new"], ["had", "new"]])
    }

    func testThePartnerCanStillBeInvitedBesideAGuest() {
        let sharing = FakePeopleSharing(people: [person(.guest("a"))])
        XCTAssertFalse(PeopleSharingText.invitesPartnerAsToday(sharing))
        sharing.canInvite = false
        XCTAssertTrue(PeopleSharingText.invitesPartnerAsToday(sharing))
        sharing.people.append(person(.first))
        XCTAssertFalse(PeopleSharingText.invitesPartnerAsToday(sharing))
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
        let steps = PeopleSharingSteps(links: LinksMade())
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

    func testThePageOpenedAgainStillHasTheLink() async {
        let sharing = FakePeopleSharing(), links = LinksMade()
        let step = PeopleSharingSteps.Step.link(tripIDs: ["a"], localPersonID: "zhe")
        await PeopleSharingSteps(links: links).run(step, with: sharing)
        await PeopleSharingSteps(links: links).run(step, with: sharing)
        XCTAssertEqual(sharing.people.count, 1)
    }

    func testALinkStillBeingMadeIsNotMadeTwiceAndBlocksNoTakingBack() async {
        let sharing = RefusingPeopleSharing(person(.guest("a"), trips: ["a"])), links = LinksMade()
        let step = PeopleSharingSteps.Step.link(tripIDs: ["a"], localPersonID: "zhe")
        let page = PeopleSharingSteps(links: links), again = PeopleSharingSteps(links: links)
        let first = Task { await page.run(step, with: sharing) }
        while sharing.answers.isEmpty { await Task.yield() }
        let second = Task { await again.run(step, with: sharing) }
        while !again.isBusy { await Task.yield() }
        let taken: Bool = await page.run(.chapters(["a"], shared: false, with: [.guest("a")]), with: sharing)
        XCTAssertTrue(taken)
        XCTAssertEqual(sharing.people.first?.tripIDs, [])
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(sharing.answers.count, 1, "one link for one face")
        sharing.answers.forEach { (answer: CheckedContinuation<Void, Never>) in answer.resume() }
        _ = await first.value
        _ = await second.value
        XCTAssertNotNil(page.link)
        XCTAssertEqual(page.link, again.link)
    }

    func testAChapterThatCouldNotBeTakenBackSaysSoAndCanBeTriedAgain() async {
        let sharing = RefusingPeopleSharing(person(.guest("a"), trips: ["a"]))
        let steps = PeopleSharingSteps(links: LinksMade())
        let step = PeopleSharingSteps.Step.chapters(["a"], shared: false, with: [.guest("a"), .guest("gone")])
        sharing.refusal = .notReady
        let done: Bool = await steps.run(step, with: sharing)
        XCTAssertFalse(done)
        XCTAssertEqual(steps.problem, "That didn’t work. Nothing has changed. Try again in a moment.")
        XCTAssertEqual(steps.failed, step)
        sharing.refusal = nil
        await steps.tryAgain(with: sharing)
        XCTAssertEqual(sharing.people.first?.tripIDs, [])
        XCTAssertNil(steps.problem, "somebody who left meanwhile needs no message")
    }

    func testNobodyToChooseMeansNoPageToChoose() {
        let sharing = FakePeopleSharing(people: [SharedPerson(id: .host("a"), state: .joined, isMine: false), person(.guest("b"), .waiting)])
        XCTAssertTrue(PeopleSharingText.canChoosePeople(sharing))
        sharing.canInvite = false
        XCTAssertTrue(PeopleSharingText.showsPeople(sharing))
        XCTAssertFalse(PeopleSharingText.canChoosePeople(sharing))
        sharing.people.append(person(.guest("c")))
        XCTAssertTrue(PeopleSharingText.canChoosePeople(sharing))
    }

    func testOfflineKeepsTheStepAndTryingAgainDoesIt() async {
        let sharing = FakePeopleSharing(people: [person(.guest("a"))])
        let steps = PeopleSharingSteps(links: LinksMade())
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
        let steps = PeopleSharingSteps(links: LinksMade())
        await steps.run(.leave(.host("a"), sendingFirst: true), with: sharing)
        XCTAssertEqual(steps.problem, "2 changes haven't been sent yet")
        XCTAssertEqual(sharing.people.count, 1)
        await steps.run(.leave(.host("a"), sendingFirst: false), with: sharing)
        XCTAssertTrue(sharing.people.isEmpty)
    }

    func testAChangeMeanwhileSaysNothing() async {
        let steps = PeopleSharingSteps(links: LinksMade())
        let done: Bool = await steps.run(.withdraw(.guest("gone")), with: FakePeopleSharing())
        XCTAssertFalse(done)
        XCTAssertNil(steps.problem)
        XCTAssertNil(steps.failed)
    }
}

/// Refuses to change who has a chapter, as when the ledger cannot be written,
/// and keeps a link waiting until the test answers.
@MainActor
private final class RefusingPeopleSharing: PeopleSharing {
    var people: [SharedPerson]
    var refusal: PeopleSharingProblem?
    /// The change after this many is refused, once.
    var refusesAfter: Int?
    let canInvite = true
    let isListRead = true
    let invitation: OpenedInvitation? = nil

    init(_ person: SharedPerson) { people = [person] }

    func setTrip(_ tripID: String, shared: Bool, with person: SharedPerson.ID) throws {
        if let refusal { throw refusal }
        if let left = refusesAfter {
            refusesAfter = left > 0 ? left - 1 : nil
            if left == 0 { throw PeopleSharingProblem.notReady }
        }
        guard let index = people.firstIndex(where: { (other: SharedPerson) -> Bool in other.id == person }) else { throw PeopleSharingProblem.changed }
        if shared { people[index].tripIDs.insert(tripID) } else { people[index].tripIDs.remove(tripID) }
    }
    /// Links that wait for iCloud.
    var answers: [CheckedContinuation<Void, Never>] = []
    func makeLink(tripIDs: Set<String>) async throws -> SharingLink {
        await withCheckedContinuation { (answer: CheckedContinuation<Void, Never>) in answers.append(answer) }
        return SharingLink(person: .guest("new"), url: URL(fileURLWithPath: "/new"))
    }
    func linkAgain(for person: SharedPerson.ID) async throws -> SharingLink { throw PeopleSharingProblem.unavailable }
    func join(_ invitation: OpenedInvitation) async throws { throw PeopleSharingProblem.unavailable }
    func dismissInvitation() {}
    func withdraw(_ person: SharedPerson.ID) async throws { throw PeopleSharingProblem.unavailable }
    func stop(with person: SharedPerson.ID) async throws { throw PeopleSharingProblem.unavailable }
    func unsentChanges(for person: SharedPerson.ID) async -> Int? { 0 }
    func leave(_ person: SharedPerson.ID, sendingFirst: Bool) async throws { throw PeopleSharingProblem.unavailable }
    func newLink(for person: SharedPerson.ID) async throws -> SharingLink { throw PeopleSharingProblem.unavailable }
}
