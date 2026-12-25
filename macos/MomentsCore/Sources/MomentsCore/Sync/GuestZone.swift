// high-risk: sharing: one zone per person shared with, and who may still join it
import Foundation

/// The zones of the people one shares with beyond `moments-shared`: one zone,
/// one zone-wide share and one guest each, so adding, removing or stopping
/// with one person never touches another.
public enum GuestZone {
    public static let zonePrefix = "moments-with-"
    static let decisionPrefix = "moments.sharing.guest."
    static let recordPrefix = "moments.decision:" + decisionPrefix

    public static func newID() -> String { UUID().uuidString.lowercased() }

    public static func zoneName(for id: String) -> String { zonePrefix + id }

    /// The guest zone's ID, or nil for any other zone name. Only a UUID
    /// counts, so no other zone's name can pass for one.
    public static func id(fromZoneName name: String) -> String? {
        guard name.hasPrefix(zonePrefix) else { return nil }
        let id = String(name.dropFirst(zonePrefix.count))
        return UUID(uuidString: id) != nil && id == id.lowercased() ? id : nil
    }

    /// The own-zone decision that carries ``GuestLedger`` between the
    /// owner's devices, as today's scope ledger travels.
    public static func decisionKey(for id: String) -> String { decisionPrefix + id }

    static func isLedgerRecord(_ id: String) -> Bool { id.hasPrefix(recordPrefix) }

    /// The zone's sync state, in a folder of its own inside the zone's, so
    /// the zone's settings are never taken for another zone's. `owned` keeps
    /// a zone of one's own apart from someone else's.
    public static func engineFolder(accountFolder: URL, id: String, owned: Bool) -> URL {
        accountFolder
            .appendingPathComponent("guests", isDirectory: true)
            .appendingPathComponent((owned ? "with-" : "from-") + id, isDirectory: true)
            .appendingPathComponent("engine", isDirectory: true)
    }
}

/// What the owner keeps about one guest zone, the same on all their devices.
public struct GuestLedger: Codable, Equatable, Sendable {
    /// The one account that joined. Once set it never changes: the zone
    /// belongs to that person for life.
    public private(set) var guestAccountID: String?
    public private(set) var joinedAt: Date?
    /// Set when the guest left or the owner stopped; never taken back.
    public private(set) var closedAt: Date?
    /// When the guest was found to have left by themselves.
    public private(set) var leftAt: Date?
    /// They were sent a new link, so the zone they left is no longer shown.
    public private(set) var renewedAt: Date?
    /// The zone this person keeps, when they opened two links: its ID, or
    /// ``first``. What another device decided here before it knew counts there.
    public private(set) var movedTo: String?
    /// Others who got in through the same link, by the devices that saw them.
    /// The zone was never theirs, but something of theirs may be here.
    /// Nil without one: a ledger written without the field reads the same.
    private var strangers: [String]?
    /// Whose zone it is: one library can have been used with two accounts.
    public private(set) var ownerAccountID: String?
    /// When a device began to make the zone. Its share follows in seconds, so
    /// until ``isBeingMade(at:)`` ends another device leaves it alone.
    public private(set) var madeAt: Date?
    public var scope: OwnerSharingScopeLedger

    public init(scope: OwnerSharingScopeLedger = OwnerSharingScopeLedger(), ownerAccountID: String? = nil, madeAt: Date? = nil) {
        self.scope = scope
        self.ownerAccountID = ownerAccountID
        self.madeAt = madeAt
    }

    /// An hour is far more than its requests may take.
    func isBeingMade(at date: Date) -> Bool { madeAt.map { abs(date.timeIntervalSince($0)) < 3600 } ?? false }

    /// Notes who joined. False for a second person: the zone is not theirs.
    @discardableResult
    public mutating func join(accountID: String, at date: Date) -> Bool {
        guard !accountID.isEmpty else { return false }
        if let guestAccountID, guestAccountID == accountID { return closedAt == nil }
        guard closedAt == nil, guestAccountID == nil else {
            strangers = Set((strangers ?? []) + [accountID]).sorted()
            return false
        }
        (guestAccountID, joinedAt) = (accountID, date)
        return true
    }

    /// Everyone who was ever in the zone, also after it closed.
    public var everyoneEverIn: Set<String> { Set((strangers ?? []) + [guestAccountID].compactMap { $0 }) }

    public mutating func close(at date: Date) { closedAt = closedAt ?? date }

    /// The guest left: it is over, and they may be sent a new link.
    mutating func leave(at date: Date) {
        leftAt = leftAt ?? date
        close(at: date)
    }

    /// `moments-shared`, which is no guest zone.
    static let first = "first"

    mutating func move(to zone: String) { movedTo = movedTo ?? zone }

    mutating func renew(at date: Date) { renewedAt = renewedAt ?? date }

    /// Nothing is shared through a closed zone.
    public var sharedTripIDs: Set<String> { closedAt == nil ? scope.sharedTripIDs : [] }

    public static func merge(_ a: GuestLedger, _ b: GuestLedger) -> GuestLedger {
        let owner: String? = [a.ownerAccountID, b.ownerAccountID].compactMap { $0 }.min()
        let made: Date? = [a.madeAt, b.madeAt].compactMap { $0 }.min()
        var merged = GuestLedger(scope: .merge(a.scope, b.scope), ownerAccountID: owner, madeAt: made)
        let joined = [a, b].filter { $0.guestAccountID != nil }.min { x, y in
            let (left, right) = (x.joinedAt ?? .distantPast, y.joinedAt ?? .distantPast)
            return left == right ? (x.guestAccountID ?? "") < (y.guestAccountID ?? "") : left < right
        }
        (merged.guestAccountID, merged.joinedAt) = (joined?.guestAccountID, joined?.joinedAt)
        var closed = [a.closedAt, b.closedAt]
        // Two people used the zone, each noted by another device.
        if let one = a.guestAccountID, let two = b.guestAccountID, one != two {
            closed.append([a.joinedAt, b.joinedAt].compactMap { $0 }.max())
        }
        merged.closedAt = closed.compactMap { $0 }.min()
        merged.leftAt = [a.leftAt, b.leftAt].compactMap { $0 }.min()
        merged.renewedAt = [a.renewedAt, b.renewedAt].compactMap { $0 }.min()
        merged.movedTo = [a.movedTo, b.movedTo].compactMap { $0 }.min()
        let others = a.everyoneEverIn.union(b.everyoneEverIn).filter { $0 != merged.guestAccountID }.sorted()
        merged.strangers = others.isEmpty ? nil : others
        return merged
    }
}

/// What may happen to a guest zone's invitation.
public enum GuestSeat: Equatable, Sendable {
    /// Nobody was invited yet: make a one-time link.
    case new
    /// The link is out and nobody used it: the same link again, or withdraw it.
    case waiting(participantID: String)
    case taken
    /// Over: delete the zone. The next invitation gets a new zone and link,
    /// so a used link never works again and nobody finds what the previous
    /// guest was shown.
    case closed

    /// CloudKit may report a guest who left as waiting again, with the used
    /// link still on them, so what the ledger remembers comes first.
    /// `joinedAccountIDs` are the accounts of those who accepted. More than
    /// one, or another than the ledger's, means a used link let someone in:
    /// the zone is over.
    public init(participants: [InvitationLinkPlan.Participant], joinedAccountIDs: Set<String>, ledger: GuestLedger) {
        let guests = participants.filter { !$0.isOwner }
        let joined = guests.filter(\.hasAccepted)
        let isSomeoneElse = ledger.guestAccountID.map { !joinedAccountIDs.isSubset(of: [$0]) } ?? false
        if ledger.closedAt != nil || joined.count > 1 || joinedAccountIDs.count > 1 || isSomeoneElse {
            self = .closed
        } else if !joined.isEmpty {
            self = .taken
        } else if ledger.guestAccountID != nil {
            self = .closed
        } else if let sent = guests.first(where: { $0.isWaiting && $0.hasOneTimeLink && !$0.wasTaken }) {
            self = .waiting(participantID: sent.id)
        } else {
            self = guests.isEmpty ? .new : .closed
        }
    }
}
