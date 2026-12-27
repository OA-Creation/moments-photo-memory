import Foundation
import XCTest
@testable import MomentsCore

@MainActor
final class OwnerChapterStepsTests: XCTestCase {
    private let lake = InMemoryChapterFriends.offeredChapterID
    private let mine = InMemoryChapterFriends.mine.id

    private func hike(_ friends: InMemoryChapterFriends) throws -> FriendChapter {
        try XCTUnwrap(friends.chapters.first { $0.id == mine })
    }

    func testSharesExactlyWhatIsTicked() async throws {
        let friends = InMemoryChapterFriends()
        let steps = OwnerChapterSteps()
        let offered = await steps.offer(of: lake, with: friends)
        var choice = ChapterShareChoice(sharing: try XCTUnwrap(offered))
        XCTAssertEqual(choice.photosToSend, ["lake-1", "lake-2", "lake-3"])
        XCTAssertEqual(choice.wordsToSend, ["lake-words"])
        XCTAssertEqual(choice.wordsWithPhotos.map(\.id), ["lake-1/lake-1-words"])
        choice.togglePhoto("lake-2")
        choice.togglePhoto("somebody-elses")
        choice.toggleWords("lake-words")
        let shared = await steps.share(choice, chapterID: lake, with: friends)
        let chapter = try XCTUnwrap(friends.sharedChapter(of: lake))
        XCTAssertEqual(chapter.id, shared)
        XCTAssertEqual(chapter.photos.map(\.libraryID), ["lake-1", "lake-3"])
        XCTAssertTrue(chapter.words.isEmpty)
        XCTAssertTrue(chapter.friendsInside.isEmpty)
    }

    func testWordsLeaveThePageWithTheirPhoto() async throws {
        let offer = try await InMemoryChapterFriends().offer(chapterID: lake)
        var choice = ChapterShareChoice(sharing: offer)
        choice.togglePhoto("lake-1")
        XCTAssertTrue(choice.wordsWithPhotos.isEmpty)
    }

    func testNothingTickedSharesNothing() async throws {
        let friends = InMemoryChapterFriends()
        let steps = OwnerChapterSteps()
        let offer = try await friends.offer(chapterID: lake)
        var choice = ChapterShareChoice(sharing: offer)
        choice.toggleEveryPhoto()
        XCTAssertFalse(choice.hasEveryPhoto)
        let shared = await steps.share(choice, chapterID: lake, with: friends)
        XCTAssertNil(shared)
        XCTAssertNil(friends.sharedChapter(of: lake))
        choice.toggleEveryPhoto()
        XCTAssertTrue(choice.hasEveryPhoto)
    }

    /// Also not one that is being taken out: the others still have it.
    func testAddOffersOnlyWhatIsNotInTheChapter() async throws {
        let friends = InMemoryChapterFriends()
        friends.isOffline = true
        let steps = OwnerChapterSteps()
        let taken = await steps.takeOut(["hike-1"], from: try hike(friends), with: friends)
        XCTAssertTrue(taken)
        let offer = ChapterOffer(name: "Weekend hike", photoIDs: ["made-up-hike-1", "new"], chapterWords: [], leftOut: [:])
        var choice = ChapterShareChoice(addingTo: try hike(friends), from: offer)
        XCTAssertEqual(choice.photoIDs, ["new"])
        XCTAssertEqual(choice.photosToSend, [])
        choice.togglePhoto("new")
        let added = await steps.add(choice, to: mine, with: friends)
        XCTAssertTrue(added)
        let after = try hike(friends)
        XCTAssertEqual([after.photosOnTheirWay, after.photosStillSeen, after.photosKept.count], [1, 1, 5])
        XCTAssertTrue(after.isOffline)
    }

    func testOfflineRemovalSaysItDidNotHappen() async throws {
        let friends = InMemoryChapterFriends()
        friends.isOffline = true
        let steps = OwnerChapterSteps()
        let ben = try XCTUnwrap(try hike(friends).friendsInside.first)
        let removed = await steps.remove(ben, from: mine, with: friends)
        XCTAssertFalse(removed)
        XCTAssertEqual(steps.problem, .init(step: .remove(name: "Ben"), error: .offline))
        XCTAssertEqual(try hike(friends).friendsInside, [ben])
        friends.isOffline = false
        let again = await steps.remove(ben, from: mine, with: friends)
        XCTAssertTrue(again)
        XCTAssertNil(steps.problem)
    }

    /// A link that was used or withdrawn is not handed out again.
    func testTheLinkGoesWithItsInvitation() async throws {
        let friends = InMemoryChapterFriends()
        let steps = OwnerChapterSteps()
        let link = await steps.invite(to: mine, with: friends)
        XCTAssertNotNil(link)
        XCTAssertEqual(steps.link(in: try hike(friends)), link)
        let old = try XCTUnwrap(try hike(friends).openInvitations.first)
        _ = await steps.remove(old, from: mine, with: friends)
        XCTAssertEqual(steps.link(in: try hike(friends)), link, "Another invitation was withdrawn, not this one")
        let new = try XCTUnwrap(try hike(friends).openInvitations.first)
        friends.change(mine) { chapter in
            for index in chapter.people.indices where chapter.people[index].id == new.id { chapter.people[index].hasJoined = true }
        }
        XCTAssertNil(steps.link(in: try hike(friends)))
        let joined = try XCTUnwrap(try hike(friends).friendsInside.first { $0.id == new.id })
        _ = await steps.remove(joined, from: mine, with: friends)
        XCTAssertNil(steps.link(in: try hike(friends)), "A used link came back with the removal")
    }

    func testTheLinkIsGoneOnceItIsWithdrawnElsewhereOrTheChapterEnds() async throws {
        let friends = InMemoryChapterFriends()
        let steps = OwnerChapterSteps()
        let link = await steps.invite(to: mine, with: friends)
        var chapter = try hike(friends)
        XCTAssertEqual(steps.link(in: chapter), link)
        chapter.state = .stopping
        XCTAssertNil(steps.link(in: chapter))
        chapter.state = .upToDate
        chapter.people.removeAll { !$0.hasJoined }
        XCTAssertNil(steps.link(in: chapter))
        // The same people in a chapter shared anew.
        let other = FriendChapter(
            id: "another", role: .owner(chapterID: "made-up-hike"), name: "Weekend hike", state: .upToDate,
            people: try hike(friends).people, photos: [], words: []
        )
        XCTAssertNil(steps.link(in: other))
    }

    func testStoppingOfflineKeepsTheChapterUntilItIsConfirmed() async throws {
        let friends = InMemoryChapterFriends()
        friends.isOffline = true
        let stopped = await OwnerChapterSteps().stop(mine, with: friends)
        XCTAssertTrue(stopped)
        XCTAssertEqual(friends.sharedChapter(of: "made-up-hike")?.state, .stopping)
        friends.isOffline = false
        try await friends.refresh()
        XCTAssertNil(friends.sharedChapter(of: "made-up-hike"))
        XCTAssertTrue(friends.ownChapters.isEmpty)
    }

    func testAProblemNamesItsStep() async {
        let friends = InMemoryChapterFriends()
        friends.nextError = .iCloudFull
        let steps = OwnerChapterSteps()
        let link = await steps.invite(to: mine, with: friends)
        XCTAssertNil(link)
        XCTAssertEqual(steps.problem, .init(step: .invite, error: .iCloudFull))
        XCTAssertNil(steps.running)
        steps.forgetProblem()
        XCTAssertNil(steps.problem)
    }

    func testAnInvitationJustUsedIsNotWithdrawn() async throws {
        let friends = InMemoryChapterFriends()
        let steps = OwnerChapterSteps()
        let open = try XCTUnwrap(try hike(friends).openInvitations.first)
        friends.change(mine) { chapter in
            for index in chapter.people.indices where chapter.people[index].id == open.id { chapter.people[index].hasJoined = true }
        }
        let withdrawn = await steps.remove(open, from: mine, with: friends)
        XCTAssertFalse(withdrawn)
        XCTAssertEqual(steps.problem?.step, .withdrawTooLate)
        XCTAssertTrue(try hike(friends).friendsInside.contains { $0.id == open.id })
    }

    func testRemovingSomebodyWhoLeftIsDone() async throws {
        let friends = InMemoryChapterFriends()
        let steps = OwnerChapterSteps()
        let ben = try XCTUnwrap(try hike(friends).friendsInside.first)
        friends.change(mine) { chapter in chapter.people.removeAll { $0.id == ben.id } }
        let removed = await steps.remove(ben, from: mine, with: friends)
        XCTAssertTrue(removed)
        XCTAssertNil(steps.problem)
    }

    /// Ended on another device while the page still asked something.
    func testNothingIsDoneInAChapterThatIsEnding() async throws {
        let friends = InMemoryChapterFriends()
        let steps = OwnerChapterSteps()
        let chapter = try hike(friends)
        let offer = ChapterOffer(name: "Weekend hike", photoIDs: ["new"], chapterWords: [], leftOut: [:])
        var choice = ChapterShareChoice(addingTo: chapter, from: offer)
        choice.togglePhoto("new")
        friends.change(mine) { $0.state = .stopping }
        let link = await steps.invite(to: mine, with: friends)
        let added = await steps.add(choice, to: mine, with: friends)
        let taken = await steps.takeOut(["hike-1"], from: chapter, with: friends)
        let removed = await steps.remove(try XCTUnwrap(chapter.friendsInside.first), from: mine, with: friends)
        XCTAssertNil(link)
        XCTAssertEqual([added, taken, removed], [false, false, false])
        XCTAssertEqual(try hike(friends).photos, chapter.photos)
        XCTAssertEqual(try hike(friends).people, chapter.people)
    }

    /// Words changed since the page opened: nothing goes before another tap.
    func testChangedWordsAreShownAgainBeforeAnythingIsShared() async throws {
        let friends = InMemoryChapterFriends()
        let steps = OwnerChapterSteps()
        let old = ChapterOffer(name: "Lake", photoIDs: ["lake-1", "lake-2", "gone"], chapterWords: [], leftOut: [:])
        var choice = ChapterShareChoice(sharing: old)
        choice.togglePhoto("lake-2")
        friends.nextError = .changed
        let shared = await steps.share(choice, chapterID: lake, with: friends)
        XCTAssertNil(shared)
        let looked = await steps.lookAgain(at: choice, of: lake, with: friends)
        let now = try XCTUnwrap(looked)
        XCTAssertNil(friends.sharedChapter(of: lake))
        XCTAssertEqual(steps.problem, .init(step: .share, error: .changed))
        XCTAssertEqual(now.photoIDs, ["lake-1", "lake-2", "lake-3"])
        XCTAssertEqual(now.photosToSend, ["lake-1"], "Ticks stay; what is new starts unticked")
        XCTAssertEqual(now.offer.chapterWords.map(\.id), ["lake-words"])
        XCTAssertEqual(now.wordsToSend, [])
        let again = await steps.share(now, chapterID: lake, with: friends)
        XCTAssertNotNil(again)
        XCTAssertNil(steps.problem)
    }

    func testChangedWordsWhileOfflineLeaveThePageAsItIs() async throws {
        let friends = InMemoryChapterFriends()
        let steps = OwnerChapterSteps()
        let choice = ChapterShareChoice(sharing: try await friends.offer(chapterID: lake))
        friends.nextError = .changed
        _ = await steps.share(choice, chapterID: lake, with: friends)
        friends.nextError = .offline
        let looked = await steps.lookAgain(at: choice, of: lake, with: friends)
        XCTAssertNil(looked)
        XCTAssertEqual(steps.problem, .init(step: .share, error: .offline))
    }

    /// Shared from another device meanwhile: the page moves on by itself.
    func testNoSecondLookOnceTheChapterIsShared() async throws {
        let friends = InMemoryChapterFriends()
        let steps = OwnerChapterSteps()
        let offer = try await friends.offer(chapterID: lake)
        let choice = ChapterShareChoice(sharing: offer)
        friends.nextError = .changed
        _ = await steps.share(choice, chapterID: lake, with: friends)
        _ = try await friends.share(chapterID: lake, name: offer.name, photoIDs: offer.photoIDs, chapterWordIDs: [])
        let looked = await steps.lookAgain(at: choice, of: lake, with: friends)
        XCTAssertNil(looked)
        XCTAssertNil(steps.problem)
    }

    func testPhotosTakenOutElsewhereComeBackUnticked() async throws {
        let friends = InMemoryChapterFriends()
        let steps = OwnerChapterSteps()
        let offer = ChapterOffer(name: "Weekend hike", photoIDs: ["added", "out"], chapterWords: [], leftOut: [:])
        var choice = ChapterShareChoice(addingTo: try hike(friends), from: offer)
        choice.toggleEveryPhoto()
        // iCloud took one of the two.
        _ = try await friends.add(photoIDs: ["added"], to: mine)
        friends.change(mine) { $0.notAdded = ["out"] }
        friends.nextError = .takenOut
        let added = await steps.add(choice, to: mine, with: friends)
        XCTAssertFalse(added)
        let looked = await steps.lookAgain(at: choice, of: "made-up-hike", with: friends)
        var now = try XCTUnwrap(looked)
        XCTAssertEqual(now.photoIDs, ["out"])
        XCTAssertEqual(now.photosToSend, [])
        XCTAssertEqual(steps.problem, .init(step: .add, error: .takenOut))
        now.togglePhoto("out")
        let again = await steps.add(now, to: mine, with: friends)
        XCTAssertTrue(again)
        XCTAssertEqual(try hike(friends).notAdded, [])
    }

    func testOtherProblemsKeepThePage() async throws {
        let friends = InMemoryChapterFriends()
        let steps = OwnerChapterSteps()
        let choice = ChapterShareChoice(sharing: try await friends.offer(chapterID: lake))
        friends.nextError = .iCloudFull
        _ = await steps.share(choice, chapterID: lake, with: friends)
        let looked = await steps.lookAgain(at: choice, of: lake, with: friends)
        XCTAssertNil(looked)
        XCTAssertEqual(steps.problem?.error, .iCloudFull)
    }

    /// Deleting goes on only once the chapter is no longer shared.
    func testEndingFirst() async throws {
        let friends = InMemoryChapterFriends()
        let steps = OwnerChapterSteps()
        XCTAssertTrue(friends.isShared(chapterID: "made-up-hike"))
        XCTAssertFalse(friends.isShared(chapterID: lake))
        XCTAssertEqual(friends.sharedChapterIDs, ["made-up-hike"])
        friends.nextError = .offline
        let failed = await steps.end(mine, with: friends)
        XCTAssertFalse(failed)
        XCTAssertEqual(steps.problem, .init(step: .stop, error: .offline))
        XCTAssertTrue(friends.isShared(chapterID: "made-up-hike"))
        // Ended on another device while the question was open.
        friends.change(mine) { $0.state = .stopping }
        XCTAssertEqual(friends.sharedChapterIDs, [])
        XCTAssertFalse(friends.isShared(chapterID: "made-up-hike"))
        let ending = await steps.end(mine, with: friends)
        XCTAssertTrue(ending)
        XCTAssertNil(steps.problem)
        let gone = await steps.end("gone", with: friends)
        XCTAssertTrue(gone)
        XCTAssertNil(steps.problem)
    }

    func testAChapterGoneFromTheLibraryIsAskedAboutUntilItEnds() async throws {
        let friends = InMemoryChapterFriends()
        XCTAssertTrue(friends.missingChapters.isEmpty)
        friends.change(mine) { (chapter: inout FriendChapter) -> Void in
            chapter.isMissingFromLibrary = true
            chapter.role = .owner(chapterID: "")
        }
        XCTAssertEqual(friends.missingChapters.map(\.id), [mine])
        XCTAssertNil(try hike(friends).libraryChapterID)
        XCTAssertEqual(friends.sharedChapterIDs, [])
        friends.isOffline = true
        let ended = await OwnerChapterSteps().end(mine, with: friends)
        XCTAssertTrue(ended)
        XCTAssertTrue(friends.missingChapters.isEmpty, "Asked again although it is ending")
    }
}
