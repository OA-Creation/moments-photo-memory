#if DEBUG
import Foundation
import MomentsCore

/// Made-up people for UI tests and the tour, on the demo's chapters:
/// `-MomentsPhonePeopleSharingDemo <mode>`.
@MainActor
enum SharePeopleDemo {
    static func requested(in arguments: [String], chapterIDs: [String]) -> FakePeopleSharing? {
        guard let index = arguments.firstIndex(of: "-MomentsPhonePeopleSharingDemo"), index + 1 < arguments.count else { return nil }
        return make(arguments[index + 1], chapterIDs: chapterIDs)
    }

    /// Mode "invitationInSettings": a link is opened while Settings is up.
    static func openLinkInSettings(in arguments: [String], session: PhoneSession, router: PhoneRouter) {
        guard arguments.contains("invitationInSettings"), let sharing = session.demoPeopleSharing else { return }
        Task { @MainActor in
            while !router.isShowingSettings { try? await Task.sleep(for: .milliseconds(200)) }
            // Long enough for the page to stand still.
            try? await Task.sleep(for: .seconds(2))
            sharing.invitation = OpenedInvitation(id: "opened", ownerAccountID: "_owner")
        }
    }

    static func make(_ mode: String, chapterIDs: [String]) -> FakePeopleSharing? {
        let since = Date(timeIntervalSince1970: 1_796_000_000)
        // Newest first, as on the Chapters page. Everybody sees the second
        // chapter, nobody the oldest, whose photos have the made-up faces.
        let few: Set<String> = Set(chapterIDs.dropFirst().prefix(1))
        let first = SharedPerson(id: .first, state: .joined, accountID: "_first", tripIDs: Set(chapterIDs.dropLast()), since: since, sync: .init())
        let guest = SharedPerson(id: .guest("mum"), state: .joined, accountID: "_mum", tripIDs: few, since: since, sync: .init())
        switch mode {
        case "people":
            return FakePeopleSharing(people: [first, guest, SharedPerson(id: .guest("waiting"), state: .waiting, tripIDs: few)])
        case "left":
            return FakePeopleSharing(people: [first, SharedPerson(id: .guest("mum"), state: .left, accountID: "_mum", tripIDs: few, since: since)])
        case "host":
            return FakePeopleSharing(people: [SharedPerson(
                id: .host("mum"), state: .joined, isMine: false, accountID: "_mum", tripIDs: few, since: since, sync: .init()
            )])
        case "empty", "invitationInSettings":
            return FakePeopleSharing()
        case "offline":
            // Somebody has joined, but not to every chapter.
            let sharing = FakePeopleSharing(people: [guest])
            sharing.problem = .offline
            return sharing
        case "invitation":
            let sharing = FakePeopleSharing()
            sharing.invitation = OpenedInvitation(id: "opened", ownerAccountID: "_owner")
            return sharing
        case "off":
            // The feature is off and only today's partner is there.
            let sharing = FakePeopleSharing(people: [first])
            sharing.canInvite = false
            return sharing
        default:
            return nil
        }
    }
}
#endif
