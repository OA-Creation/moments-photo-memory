import Foundation
import Testing
@testable import MomentsCore

/// Everybody who has a chapter is counted, and nothing is called for two while
/// somebody else may still have it. All data is synthetic.
@MainActor
struct PeopleAudienceTests {
    private func person(
        _ id: SharedPerson.ID, _ state: SharedPerson.State, _ tripIDs: Set<String>, isMine: Bool = true, knows: Bool = true
    ) -> SharedPerson {
        SharedPerson(id: id, state: state, isMine: isMine, tripIDs: tripIDs, knowsTrips: knows)
    }

    private func answer(
        _ people: [SharedPerson], _ chapterID: String? = "kyoto", read: Bool = true
    ) -> PeopleAudience {
        let sharing = FakePeopleSharing(people: people)
        sharing.isListRead = read
        return PeopleAudience.resolve(sharing, chapterID: chapterID)
    }

    /// The feature off and nobody but today's partner: every page keeps its old answer.
    @Test func withOnlyTodaysPartnerNothingChanges() {
        let first = person(.first, .joined, ["kyoto"])
        let lists: [[SharedPerson]] = [
            [], [first], [person(.first, .waiting, ["kyoto"])], [person(.first, .closing, ["kyoto"])],
        ]
        for people in lists {
            #expect(answer(people) == .partnerOnly)
            #expect(answer(people, nil) == .partnerOnly)
            let sharing = FakePeopleSharing(people: people)
            sharing.canInvite = false
            #expect(sharing.chapterIDsWithMorePeople == [])
            for words in [WordsAudience.onlyMe, .bothOfUs, .unsure] {
                #expect(words.counting(answer(people)) == words)
            }
            for isRead in [true, false] {
                sharing.isListRead = isRead
                #expect(sharing.isOnlyForTwo(chapterID: "kyoto"), "the faces on the cover do not wait for the list")
            }
        }
    }

    @Test func everybodyWithTheChapterIsCounted() {
        let first = person(.first, .joined, ["kyoto"])
        let others: [SharedPerson] = [
            person(.guest("a"), .joined, ["kyoto"]), person(.guest("b"), .waiting, ["kyoto"]),
            person(.guest("c"), .closing, ["kyoto"]), person(.host("h"), .joined, ["kyoto"], isMine: false),
        ]
        for other in others {
            #expect(answer([other]) == .morePeople)
            #expect(answer([first, other]) == .morePeople)
            let sharing = FakePeopleSharing(people: [first, other, person(.guest("d"), .left, ["rome"])])
            #expect(sharing.chapterIDsWithMorePeople == ["kyoto"])
            #expect(!sharing.isOnlyForTwo(chapterID: "kyoto"))
        }
    }

    /// Taken back a moment ago, or moved out of their chapter: they still have
    /// it. And a photo a guest took, also one who left, never went to the partner.
    @Test func whoMayStillHaveACopyIsCounted() {
        let first = person(.first, .joined, ["kyoto"]), invited = person(.first, .waiting, ["kyoto"])
        let others: [SharedPerson] = [
            person(.guest("a"), .joined, ["oslo"]), person(.guest("c"), .closing, []), person(.guest("l"), .left, ["kyoto"]), person(.host("h"), .joined, [], isMine: false, knows: false)]
        for other in others {
            #expect(answer([first, other]) == .morePeople, "not \"you both\"")
            #expect(answer([invited, other]) == .morePeople, "not \"after joining\"")
            #expect(answer([first, other], "rome") == .notKnown, "nor that anybody has it")
            #expect(answer([other], nil) == .notKnown)
            #expect(!FakePeopleSharing(people: [first, other]).isOnlyForTwo(chapterID: "kyoto"))
        }
        // As far as this device knows nobody opened that link.
        #expect(answer([first, person(.guest("b"), .waiting, ["oslo"])]) == .partnerOnly)
        #expect(answer([first, person(.guest("b"), .waiting, [], knows: false)]) == .morePeople)
    }

    @Test func nothingIsSaidWhileTheListIsNotRead() {
        let first = person(.first, .joined, ["kyoto"]), guest = person(.guest("a"), .joined, ["kyoto"])
        #expect(answer([], read: false) == .notKnown)
        #expect(answer([first], read: false) == .notKnown)
        #expect(answer([first, guest], read: false) == .notKnown)
        let sharing = FakePeopleSharing(people: [first])
        sharing.isListRead = false
        #expect(!sharing.isOnlyForTwo(chapterID: "kyoto"), "with the feature on somebody may be missing")
        sharing.canInvite = false
        sharing.people = [first, guest]
        #expect(!sharing.isOnlyForTwo(chapterID: "kyoto"))
    }

    @Test func wordsSomebodyElseMayReadAreNotCalledPrivate() {
        for people in [PeopleAudience.notKnown, .morePeople] {
            #expect(WordsAudience.onlyMe.counting(people) == .unsure)
            #expect(WordsAudience.bothOfUs.counting(people) == .unsure)
        }
    }
}
