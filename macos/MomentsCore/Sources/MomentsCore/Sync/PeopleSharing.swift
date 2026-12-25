// high-risk: sharing: what the pages read and call to share with each person
import Foundation
import Observation

/// One person shared with, as the pages show them: whoever is in
/// `moments-shared`, and one for each guest zone. Someone who shares with this
/// person and is shared with too has two, one for each direction.
public struct SharedPerson: Identifiable, Equatable, Sendable {
    public enum ID: Hashable, Sendable {
        /// Today's share, on either side.
        case first
        /// A zone of this person's own, by its ID (``GuestZone``).
        case guest(String)
        /// Somebody else's zone, which this person joined.
        case host(String)
    }

    public enum State: Equatable, Sendable {
        /// The link is out and nobody opened it.
        case waiting
        case joined
        /// They left by themselves. A new link starts anew, with these chapters.
        case left
        /// Being stopped, withdrawn or left; iCloud has not answered yet.
        case closing
    }

    public struct Sync: Equatable, Sendable {
        public var isSyncing: Bool
        /// Changes that iCloud has not taken yet.
        public var pendingCount: Int
        public var isStorageFull: Bool
        public var trouble: SyncTrouble?
        /// False until the first pass with them since the app started: whether
        /// anything is new is not known then.
        public var hasSynced: Bool
        /// iCloud holds something this version can't read: syncing stopped.
        public var needsUpdate: Bool
        /// Nothing waits and nothing went wrong.
        public var isCurrent: Bool { hasSynced && !needsUpdate && !isSyncing && pendingCount == 0 && !isStorageFull && trouble == nil }

        public init(isSyncing: Bool = false, pendingCount: Int = 0, isStorageFull: Bool = false, trouble: SyncTrouble? = nil, hasSynced: Bool = true, needsUpdate: Bool = false) {
            self.isSyncing = isSyncing
            self.pendingCount = pendingCount
            self.isStorageFull = isStorageFull
            self.trouble = trouble
            self.hasSynced = hasSynced
            self.needsUpdate = needsUpdate
        }
    }

    public let id: ID
    public var state: State
    /// This person shares with them, so chapters can be changed and sharing
    /// stopped. False: they share with this person, who can only leave.
    public var isMine: Bool
    /// Their iCloud account. Nil until they joined, and when nobody knows it.
    public var accountID: String?
    /// The chapters shared, also those iCloud has not taken yet.
    public var tripIDs: Set<String>
    /// False while it is not known which: their ledger can't be read, or
    /// their zone was not read yet. `tripIDs` then says nothing.
    public var knowsTrips: Bool
    /// When they joined, or this person joined them.
    public var since: Date?
    /// Nil while this device does not sync with them.
    public var sync: Sync?

    public init(
        id: ID, state: State, isMine: Bool = true, accountID: String? = nil,
        tripIDs: Set<String> = [], knowsTrips: Bool = true, since: Date? = nil, sync: Sync? = nil
    ) {
        self.id = id
        self.state = state
        self.isMine = isMine
        self.accountID = accountID
        self.tripIDs = tripIDs
        self.knowsTrips = knowsTrips
        self.since = since
        self.sync = sync
    }
}

/// A link for one person: the first who opens it gets the place.
public struct SharingLink: Equatable, Sendable {
    public let person: SharedPerson.ID
    public let url: URL

    public init(person: SharedPerson.ID, url: URL) {
        self.person = person
        self.url = url
    }
}

/// A link this person opened. Nothing is joined before they say so.
public struct OpenedInvitation: Identifiable, Equatable, Sendable {
    /// The zone's ID (``GuestZone``), or the name of today's share.
    public let id: String
    public let ownerAccountID: String?
    /// The link leads into the other person's `moments-shared`.
    public var isFirst: Bool { id == SyncStateStore.defaultZoneName }

    public init(id: String, ownerAccountID: String?) {
        self.id = id
        self.ownerAccountID = ownerAccountID
    }
}

/// Why something was not done. Nothing changed then, here or in iCloud,
/// so the page keeps what was chosen.
public enum PeopleSharingProblem: Error, Equatable, Sendable {
    case offline
    /// iCloud refused for another reason.
    case refused
    /// It was different by the time iCloud answered: someone joined, left or
    /// was stopped, or the account changed. The list shows how it is now.
    case changed
    /// Not signed in, still starting, or this step already runs.
    case notReady
    /// Sending first, before leaving, left this many changes unsent.
    case unsent(Int)
    /// The feature is off, or this step is not built yet.
    case unavailable
}

/// The people shared with, and everything a page can do about them. Every
/// call throws only ``PeopleSharingProblem``.
@MainActor
public protocol PeopleSharing: AnyObject {
    /// Everyone who has access, whom a link waits for, or who left; those with
    /// access also while the feature is off.
    var people: [SharedPerson] { get }
    /// Whether `people` is everyone. False until it was read once, and while
    /// it can't be: nobody in the list then does not mean nobody.
    var isListRead: Bool { get }
    /// Every chapter of this person's own devices has reached this one. One in
    /// ``SharedPerson/tripIDs`` that the library lacks was deleted then; it
    /// stays in the choice, as it may come back. False while that isn't known.
    var hasEveryOwnChapter: Bool { get }
    /// Whether new people can be invited. Off, the list and stopping still work.
    var canInvite: Bool { get }
    /// The link this person opened and has not answered.
    var invitation: OpenedInvitation? { get }

    /// A new link for somebody who is not in the list. It needs iCloud; the
    /// person is in the list as `waiting` once it returns.
    func makeLink(tripIDs: Set<String>) async throws -> SharingLink
    /// The link of somebody `waiting` again: the same one, never a second place.
    func linkAgain(for person: SharedPerson.ID) async throws -> SharingLink
    /// Shares one chapter with somebody who joined or is waited for, or takes
    /// it back. Works offline and goes out later.
    func setTrip(_ tripID: String, shared: Bool, with person: SharedPerson.ID) throws

    /// Joins with the link that was opened.
    func join(_ invitation: OpenedInvitation) async throws
    /// Puts the opened link aside. It still works.
    func dismissInvitation()

    /// Takes back a link nobody used.
    func withdraw(_ person: SharedPerson.ID) async throws
    /// Ends sharing with one person. Nobody else notices.
    func stop(with person: SharedPerson.ID) async throws
    /// How many of this person's changes iCloud has not taken: ask before
    /// leaving. May take a sync. Nil when it can't be told, so say so instead
    /// of "nothing": their zone was not read, or needs a newer version of the app.
    func unsentChanges(for person: SharedPerson.ID) async -> Int?
    /// `sendingFirst`: what waits goes out before; when some of it cannot,
    /// the person stays and this throws ``PeopleSharingProblem/unsent(_:)``.
    func leave(_ person: SharedPerson.ID, sendingFirst: Bool) async throws
    /// A new link for somebody who left, with the chapters they had.
    func newLink(for person: SharedPerson.ID) async throws -> SharingLink
}

public extension PeopleSharing {
    func leave(_ person: SharedPerson.ID) async throws { try await leave(person, sendingFirst: false) }

    /// A ledger can't be read, so whose photos and words may go to whom is not
    /// known: sharing in `moments-shared` waits until it can (``KnownGuests``).
    var waitsForLedger: Bool {
        people.contains { (person: SharedPerson) -> Bool in person.isMine && !person.knowsTrips }
    }

    /// Who can see a chapter, or will once they open their link.
    func people(sharing tripID: String) -> [SharedPerson] {
        people.filter { (person: SharedPerson) -> Bool in
            person.isMine && person.state != .left && person.tripIDs.contains(tripID)
        }
    }
}

@MainActor
extension PeopleSharing {
    public var hasEveryOwnChapter: Bool { false }
}

#if DEBUG
/// For previews and tests: does what the real one does, in memory.
@MainActor
@Observable
public final class FakePeopleSharing: PeopleSharing {
    public var people: [SharedPerson]
    public var isListRead = true
    public var hasEveryOwnChapter = true
    public var canInvite = true
    public var invitation: OpenedInvitation?
    /// Every call that needs iCloud throws this while it is set.
    @ObservationIgnored public var problem: PeopleSharingProblem?
    /// Changes that never go out, however often they are tried.
    @ObservationIgnored public var unsent = 0
    @ObservationIgnored private var made = 0

    public init(people: [SharedPerson] = []) { self.people = people }

    /// One of each kind; `example-trip-1` to `-3` are the chapters.
    public static func example() -> FakePeopleSharing {
        let since = Date(timeIntervalSince1970: 1_770_000_000)
        return FakePeopleSharing(people: [
            SharedPerson(id: .first, state: .joined, accountID: "_first", tripIDs: ["example-trip-1", "example-trip-2"], since: since, sync: .init()),
            SharedPerson(id: .guest("joined"), state: .joined, accountID: "_guest", tripIDs: ["example-trip-1"], since: since, sync: .init(isSyncing: true, pendingCount: 3)),
            SharedPerson(id: .guest("waiting"), state: .waiting, tripIDs: ["example-trip-3"]),
            SharedPerson(id: .guest("left"), state: .left, accountID: "_left", tripIDs: ["example-trip-1"], since: since),
            SharedPerson(id: .host("host"), state: .joined, isMine: false, accountID: "_host", tripIDs: ["example-trip-4"], since: since, sync: .init()),
        ])
    }

    /// What happens when the person a link waits for opens it.
    public func opened(_ id: SharedPerson.ID, accountID: String, at date: Date = .now) {
        guard let index = people.firstIndex(where: { $0.id == id && $0.state == .waiting }) else { return }
        people[index].state = .joined
        people[index].accountID = accountID
        people[index].since = date
        people[index].sync = .init()
    }

    public func makeLink(tripIDs: Set<String>) async throws -> SharingLink {
        guard canInvite else { throw PeopleSharingProblem.unavailable }
        if let problem { throw problem }
        made += 1
        let id = SharedPerson.ID.guest("fake-\(made)")
        people.append(SharedPerson(id: id, state: .waiting, tripIDs: tripIDs))
        return try link(id)
    }

    public func linkAgain(for person: SharedPerson.ID) async throws -> SharingLink {
        _ = try index(of: person, in: .waiting)
        return try link(person)
    }

    public func setTrip(_ tripID: String, shared: Bool, with person: SharedPerson.ID) throws {
        guard let index = people.firstIndex(where: { $0.id == person && $0.isMine && ($0.state == .joined || $0.state == .waiting) }) else {
            throw PeopleSharingProblem.changed
        }
        if shared { people[index].tripIDs.insert(tripID) } else { people[index].tripIDs.remove(tripID) }
    }

    public func join(_ invitation: OpenedInvitation) async throws {
        if let problem { throw problem }
        guard self.invitation == invitation else { throw PeopleSharingProblem.changed }
        self.invitation = nil
        people.append(SharedPerson(
            id: .host(invitation.id), state: .joined, isMine: false,
            accountID: invitation.ownerAccountID, since: .now, sync: .init(isSyncing: true)
        ))
    }

    public func dismissInvitation() { invitation = nil }

    public func withdraw(_ person: SharedPerson.ID) async throws { people.remove(at: try index(of: person, in: .waiting)) }
    public func stop(with person: SharedPerson.ID) async throws {
        let index = try index(of: person, in: .joined)
        guard people[index].isMine else { throw PeopleSharingProblem.changed }
        people.remove(at: index)
    }
    public func unsentChanges(for person: SharedPerson.ID) async -> Int? { unsent }
    public func leave(_ person: SharedPerson.ID, sendingFirst: Bool) async throws {
        let index = try index(of: person, in: .joined)
        guard !people[index].isMine else { throw PeopleSharingProblem.changed }
        if sendingFirst, unsent > 0 { throw PeopleSharingProblem.unsent(unsent) }
        people.remove(at: index)
    }
    public func newLink(for person: SharedPerson.ID) async throws -> SharingLink {
        let index = try index(of: person, in: .left)
        let link = try await makeLink(tripIDs: people[index].tripIDs)
        people.remove(at: index)
        return link
    }

    private func index(of person: SharedPerson.ID, in state: SharedPerson.State) throws -> Int {
        if let problem { throw problem }
        guard let index = people.firstIndex(where: { $0.id == person && $0.state == state }) else {
            throw PeopleSharingProblem.changed
        }
        return index
    }

    private func link(_ person: SharedPerson.ID) throws -> SharingLink {
        let name: String
        switch person {
        case .first: name = "first"
        case .guest(let id), .host(let id): name = id
        }
        guard let url = URL(string: "https://example.com/share/\(name)") else { throw PeopleSharingProblem.refused }
        return SharingLink(person: person, url: url)
    }
}
#endif
