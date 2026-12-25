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

    /// Whether a chapter's Share button asks with whom. Not when there would be
    /// nobody to choose and no link to make, nor before iCloud is ready while
    /// nobody has joined: today's button says what is missing then.
    static func asks(_ people: (any PeopleSharing)?, phase: SharingController.Phase?) -> Bool {
        guard let people, PeopleSharingText.showsPeople(people) else { return false }
        if !joined(people).isEmpty { return true }
        guard people.canInvite else { return false }
        if isExample { return true }
        switch phase {
        case .notShared, .invited, .shared: return true
        default: return false
        }
    }

    /// The people in a chapter's photos who can be sent a link: named, not
    /// oneself, and not the partner while today's share is with them.
    static func offered(_ found: [PeopleStripEntry], relations: PersonRelations, by sharing: any PeopleSharing) -> [PeopleStripEntry] {
        guard sharing.canInvite else { return [] }
        var offered: [PeopleStripEntry] = []
        for var entry in found {
            guard let personID = entry.personID, entry.name != nil else { continue }
            entry.relation = relations.relation(of: personID)
            if PeopleSharingText.isOffered(entry.relation, people: sharing.people) { offered.append(entry) }
        }
        return offered
    }

    /// The person for a text that counts their chapters, and for nothing else.
    /// A chapter of one's own that this library lacks was deleted once every
    /// chapter is known to be here. Until then, and in somebody else's share,
    /// it may still arrive: the text gives no number, since any could be untrue.
    static func counted(_ person: SharedPerson, existing: Set<String>, in sharing: any PeopleSharing) -> SharedPerson {
        var counted = person
        if person.isMine && sharing.hasEveryOwnChapter {
            counted.tripIDs.formIntersection(existing)
        } else if !person.tripIDs.isSubset(of: existing) {
            counted.knowsTrips = false
        }
        return counted
    }

    /// The chapters somebody sees, or will once they open their link.
    static func sharedTripIDs(by sharing: (any PeopleSharing)?) -> Set<String> {
        guard let sharing, PeopleSharingText.showsPeople(sharing) else { return [] }
        return sharing.people.reduce(into: Set<String>()) { (ids: inout Set<String>, person: SharedPerson) -> Void in
            if person.isMine && person.state != .left { ids.formUnion(person.tripIDs) }
        }
    }

    /// Whether anybody sees this chapter, for its button and its badge.
    static func isShared(_ tripID: String, by sharing: (any PeopleSharing)?) -> Bool {
        sharedTripIDs(by: sharing).contains(tripID)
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

/// What the chapter pages need of it: whether Share asks with whom, and which
/// chapters somebody sees. A value of its own, so that a change in how syncing
/// goes, which `PeopleSharing.people` holds too, draws no chapter again.
struct SharedWithPeople: Equatable {
    var asks = false
    var tripIDs: Set<String> = []
}

private struct SharedWithPeopleKey: EnvironmentKey {
    static let defaultValue = SharedWithPeople()
}

/// Hands a window the people shared with. Only this reads them for the
/// chapter pages; `content` is drawn again only where a value changed.
struct SharePeopleEnvironment: ViewModifier {
    let sharing: SharingController

    func body(content: Content) -> some View {
        let people: any PeopleSharing = SharePeople.source(sharing)
        let shown = SharedWithPeople(asks: SharePeople.asks(people, phase: sharing.phase), tripIDs: SharePeople.sharedTripIDs(by: people))
        content
            .environment(\.peopleSharing, people)
            .environment(\.sharedWithPeople, shown)
    }
}

extension EnvironmentValues {
    var sharedWithPeople: SharedWithPeople {
        get { self[SharedWithPeopleKey.self] }
        set { self[SharedWithPeopleKey.self] = newValue }
    }

    var peopleSharing: (any PeopleSharing)? {
        get { self[PeopleSharingKey.self] }
        set { self[PeopleSharingKey.self] = newValue }
    }
}

extension SharePeople {
    /// What the app hands its windows.
    static func source(_ sharing: SharingController) -> any PeopleSharing {
        #if DEBUG
        if let testExample { return testExample }
        #endif
        return sharing.peopleSharing
    }

    /// Made-up people, in a copy that has no iCloud.
    static var isExample: Bool {
        #if DEBUG
        return testExample != nil
        #else
        return false
        #endif
    }

    #if DEBUG
    private static let testExample: FakePeopleSharing? = example(UserDefaults.standard.string(forKey: "MomentsUITestSharePeople"))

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
        case "unread":
            sharing = FakePeopleSharing(people: [first, second])
            sharing.people[1].tripIDs = []
            sharing.people[1].knowsTrips = false
        default: sharing = FakePeopleSharing(people: [first, second, waiting, left, host])
        }
        sharing.canInvite = state != "off"
        if state.lowercased().hasSuffix("offline") { sharing.problem = .offline }
        if state == "invited" { sharing.invitation = OpenedInvitation(id: "invited", ownerAccountID: "_owner") }
        return sharing
    }
    #endif
}
