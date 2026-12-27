import Foundation
import MomentsCore

/// What the owner's pages say, the same on the Mac and the iPhone. Every
/// sentence tells what the friends can see now, never more than is known.
enum OwnerChapterText {
    static func leftOut(_ offer: ChapterOffer) -> [String] {
        ChapterOffer.LeftOut.allCases.compactMap { (kind: ChapterOffer.LeftOut) -> String? in
            guard let count = offer.leftOut[kind], count > 0 else { return nil }
            switch kind {
            case .othersPhotos: return String(localized: "\(count) photos from other people", table: "ChapterFriends")
            case .othersWords: return String(localized: "\(count) memories your partner wrote", table: "ChapterFriends")
            case .sealedWords: return String(localized: "\(count) memories waiting to open together", table: "ChapterFriends")
            case .aiTexts: return String(localized: "\(count) texts written by AI", table: "ChapterFriends")
            case .dayAndPlaceWords: return String(localized: "\(count) memories about a day or a place", table: "ChapterFriends")
            }
        }
    }

    /// What did not happen, then why. `hasFriends`: somebody is in the chapter.
    static func problem(_ problem: OwnerChapterSteps.Problem, hasFriends: Bool) -> (what: String, why: String) {
        let reason: String = SharedChapterText.sentence(for: problem.error)
        switch (problem.step, problem.error) {
        case (.withdrawTooLate, _):
            return (whatDidNotHappen(problem.step, hasFriends), String(localized: "You can still remove them from the chapter.", table: "ChapterFriends"))
        case (.share, .alreadyShared):
            return (reason, String(localized: "It was shared on another device.", table: "ChapterFriends"))
        case (_, .changed):
            return (whatDidNotHappen(problem.step, hasFriends), String(localized: "Something you wrote here has changed since you opened this page. Have another look before you share it.", table: "ChapterFriends"))
        case (_, .takenOut):
            return (
                String(localized: "Some photos haven't been added.", table: "ChapterFriends"),
                String(localized: "They were taken out on another device. Choose them again if you want to add them.", table: "ChapterFriends")
            )
        default:
            return (whatDidNotHappen(problem.step, hasFriends), reason)
        }
    }

    private static func whatDidNotHappen(_ step: OwnerChapterSteps.Step, _ hasFriends: Bool) -> String {
        switch step {
        case .look: return String(localized: "Couldn't look up what can be shared.", table: "ChapterFriends")
        case .share: return String(localized: "Nothing has been shared.", table: "ChapterFriends")
        case .add: return String(localized: "The photos haven't been added.", table: "ChapterFriends")
        case .takeOut:
            return hasFriends
                ? String(localized: "The photos haven't been taken out. Your friends can still see them.", table: "ChapterFriends")
                : String(localized: "The photos haven't been taken out.", table: "ChapterFriends")
        case .invite: return String(localized: "There is no link yet.", table: "ChapterFriends")
        case .stop: return notStopped(hasFriends)
        case .remove(let name): return String(localized: "\(name ?? SharedChapterText.unnamed) hasn't been removed and can still see the chapter.", table: "ChapterFriends")
        case .withdraw: return String(localized: "The invitation hasn't been withdrawn. Its link still works.", table: "ChapterFriends")
        case .withdrawTooLate: return String(localized: "Somebody has just joined with this link.", table: "ChapterFriends")
        }
    }

    private static func notStopped(_ hasFriends: Bool) -> String {
        hasFriends
            ? String(localized: "Sharing hasn't stopped yet. Your friends can still see the chapter.", table: "ChapterFriends")
            : String(localized: "Sharing hasn't stopped yet.", table: "ChapterFriends")
    }

    /// What was done here and has not happened for the friends yet, or nothing.
    static func waiting(in chapter: FriendChapter) -> [String] {
        let hasFriends: Bool = !chapter.friendsInside.isEmpty
        if chapter.state == .stopping { return [notStopped(hasFriends)] }
        var lines: [String] = []
        let seen: Int = chapter.photosStillSeen
        let coming: Int = chapter.photosOnTheirWay
        if seen > 0 {
            lines.append(hasFriends
                ? String(localized: "Your friends can still see \(seen) photos you took out.", table: "ChapterFriends")
                : String(localized: "\(seen) photos haven't been taken out yet.", table: "ChapterFriends"))
        }
        if coming > 0 {
            lines.append(hasFriends
                ? String(localized: "\(coming) photos haven't reached your friends yet.", table: "ChapterFriends")
                : String(localized: "\(coming) photos aren't shared yet.", table: "ChapterFriends"))
        }
        return lines
    }

    static func missing(_ chapter: FriendChapter) -> String? {
        guard chapter.isMissing else { return nil }
        return String(localized: "No longer among your chapters. Friends in it can still see it.", table: "ChapterFriends")
    }

    /// Photos that waited to be added and never will be by themselves.
    static func notAdded(in chapter: FriendChapter) -> String? {
        let count: Int = chapter.notAdded.count
        guard count > 0, chapter.state != .stopping else { return nil }
        return String(localized: "\(count) photos weren't added because they were taken out on another device.", table: "ChapterFriends")
    }

    /// How a waiting thing goes on. `isOffline` only when that is known.
    static func goesOn(isOffline: Bool) -> String {
        isOffline
            ? String(localized: "It happens by itself once you're online.", table: "ChapterFriends")
            : String(localized: "Moments keeps trying by itself.", table: "ChapterFriends")
    }

    /// A line under the chapter's name in a list: who is in it, how much.
    static func summary(of chapter: FriendChapter) -> String {
        let inside: Int = chapter.friendsInside.count
        let who: String
        if inside > 0 {
            who = String(localized: "\(inside) friends", table: "ChapterFriends")
        } else if !chapter.openInvitations.isEmpty {
            who = String(localized: "Waiting for the link to be opened", table: "ChapterFriends")
        } else {
            who = String(localized: "Nobody invited yet", table: "ChapterFriends")
        }
        return who + " · " + SharedChapterText.photos(chapter.photosKept.count)
    }

    // MARK: People

    static func name(of person: FriendChapter.Person) -> String {
        if person.isMe { return String(localized: "Me") }
        if !person.hasJoined { return String(localized: "Someone you invited", table: "ChapterFriends") }
        return person.name ?? SharedChapterText.unnamed
    }

    static func standing(of person: FriendChapter.Person) -> String {
        if person.isOwner { return String(localized: "You share it", table: "ChapterFriends") }
        return person.hasJoined ? String(localized: "Joined") : String(localized: "Waiting for the link to be opened", table: "ChapterFriends")
    }

    // MARK: Questions

    static func inviteTitle(_ chapter: FriendChapter) -> String {
        String(localized: "Invite someone to “\(chapter.name)”?", table: "ChapterFriends")
    }

    static var inviteMessage: String {
        String(localized: "They will see all the photos here, where they were taken, what everybody here writes, and anything added later. The link lets one person in.", table: "ChapterFriends")
    }

    static func removeTitle(_ person: FriendChapter.Person) -> String {
        person.hasJoined
            ? String(localized: "Remove \(name(of: person))?", table: "ChapterFriends")
            : String(localized: "Withdraw this invitation?", table: "ChapterFriends")
    }

    static func removeMessage(_ person: FriendChapter.Person) -> String {
        person.hasJoined
            ? String(localized: "The chapter disappears from their devices. What they wrote stays here, and the others still see it.", table: "ChapterFriends")
            : String(localized: "The link stops working. You can make a new one at any time.", table: "ChapterFriends")
    }

    static func removeAnswer(_ person: FriendChapter.Person) -> String {
        person.hasJoined ? String(localized: "Remove", table: "ChapterFriends") : String(localized: "Withdraw", table: "ChapterFriends")
    }

    static func stopTitle(_ chapter: FriendChapter) -> String {
        String(localized: "Stop sharing “\(chapter.name)” with friends?", table: "ChapterFriends")
    }

    static var stopMessage: String {
        String(localized: "The chapter disappears from everyone's devices, and what your friends wrote here is deleted for good. Your photos and memories stay as they are.", table: "ChapterFriends")
    }
}
