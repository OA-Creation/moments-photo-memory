// high-risk: sharing: where the Mac's pages for sharing with chosen people get whom to show
import Foundation
import MomentsCore
import SwiftUI

/// Sharing with chosen people on the Mac (docs/design/approved/mac-share-people.md).
/// The pages read and call `PeopleSharing` only; their words are in
/// `PeopleSharingText`, which the iPhone uses too.
@MainActor
enum SharePeople {
    /// Whom the picker offers a tick for: those who joined.
    static func joined(_ sharing: any PeopleSharing) -> [SharedPerson] {
        sharing.people.filter { (person: SharedPerson) -> Bool in
            person.isMine && (person.state == .joined || person.state == .closing)
        }
    }

    /// Whether anybody sees this chapter, for its button and its badge.
    static func isShared(_ tripID: String, by sharing: (any PeopleSharing)?) -> Bool {
        guard let sharing, PeopleSharingText.showsPeople(sharing) else { return false }
        return !sharing.people(sharing: tripID).isEmpty
    }

    /// The names of the others who joined and go on seeing a chapter `person` loses.
    static func others(seeing tripID: String, besides person: SharedPerson.ID, in sharing: any PeopleSharing, partnerName: String) -> [String] {
        let others: [SharedPerson] = sharing.people(sharing: tripID).filter { (other: SharedPerson) -> Bool in
            other.id != person && other.state == .joined
        }
        return others.map { (other: SharedPerson) -> String in PeopleSharingText.name(of: other, partnerName: partnerName) }
    }
}

// MARK: - Where the pages get it

private struct PeopleSharingKey: EnvironmentKey {
    static let defaultValue: (any PeopleSharing)? = nil
}

extension EnvironmentValues {
    var peopleSharing: (any PeopleSharing)? {
        get { self[PeopleSharingKey.self] }
        set { self[PeopleSharingKey.self] = newValue }
    }
}

extension SharePeople {
    /// What the app hands its windows. `SharingController.peopleSharing` takes
    /// this place once it exists; until then only UI tests have anybody to show.
    static let source: (any PeopleSharing)? = {
        #if DEBUG
        return example(UserDefaults.standard.string(forKey: "MomentsUITestSharePeople"))
        #else
        return nil
        #endif
    }()

    #if DEBUG
    /// UI tests (`-MomentsUITestSharePeople people`): made-up people around the
    /// demo chapters. Nothing talks to iCloud.
    static func example(_ state: String?) -> FakePeopleSharing? {
        guard let state else { return nil }
        let since = Date(timeIntervalSince1970: 1_796_000_000)
        let first = SharedPerson(id: .first, state: .joined, accountID: "_first", tripIDs: ["journeyA", "journeyB"], since: since, sync: .init())
        let second = SharedPerson(id: .guest("second"), state: .joined, accountID: "_second", tripIDs: ["journeyA"], since: since, sync: .init())
        let waiting = SharedPerson(id: .guest("waiting"), state: .waiting, tripIDs: ["journeyB"])
        let left = SharedPerson(id: .guest("left"), state: .left, accountID: "_left", tripIDs: ["journeyA"], since: since)
        let host = SharedPerson(id: .host("host"), state: .joined, isMine: false, accountID: "_host", tripIDs: ["journeyB"], since: since, sync: .init())
        let sharing: FakePeopleSharing
        switch state {
        case "empty", "emptyOffline": sharing = FakePeopleSharing()
        case "off": sharing = FakePeopleSharing(people: [first])
        default: sharing = FakePeopleSharing(people: [first, second, waiting, left, host])
        }
        sharing.canInvite = state != "off"
        if state.lowercased().hasSuffix("offline") { sharing.problem = .offline }
        if state == "invited" { sharing.invitation = OpenedInvitation(id: "invited", ownerAccountID: "_owner") }
        return sharing
    }
    #endif
}
