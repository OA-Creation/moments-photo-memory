// high-risk: sharing: makes the zone and the one-time link of each person shared with
import Foundation

/// What this device keeps in the account's folder about guest zones, beside
/// the ledgers, which all of the person's devices have. It lies with the
/// zones' sync state, which a restored backup leaves in place
/// (``SyncStateStore/forgetProgressAfterRestore(root:restoredAt:rebuildingEmptyLibrary:fileManager:indexedCircleIDs:)``).
public struct GuestZoneIndex: Codable, Equatable, Sendable {
    /// Zones this device began to make and whose link may never have gone
    /// out: to finish or to clear away after a restart.
    public var begun: Set<String> = []

    public init() {}

    public static func fileURL(accountFolder: URL) -> URL {
        accountFolder.appendingPathComponent("guests", isDirectory: true).appendingPathComponent("index.json")
    }

    /// Throws when the file cannot be read now, so it is not taken for empty
    /// and written over. A damaged one is put aside, or nobody could be
    /// invited again; ``GuestInvitations/linkAgain(id:)`` finds what it knew.
    public static func load(accountFolder: URL) throws -> GuestZoneIndex {
        let url = fileURL(accountFolder: accountFolder)
        guard FileManager.default.fileExists(atPath: url.path) else { return GuestZoneIndex() }
        let data = try Data(contentsOf: url)
        if let index = try? JSONDecoder().decode(GuestZoneIndex.self, from: data) { return index }
        let aside = url.deletingLastPathComponent().appendingPathComponent("index-damaged-\(UUID().uuidString).json")
        try FileManager.default.moveItem(at: url, to: aside)
        return GuestZoneIndex()
    }

    public func save(accountFolder: URL) throws {
        let url = Self.fileURL(accountFolder: accountFolder)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}

/// A guest zone's share, as iCloud has it now.
public struct GuestShare: Equatable, Sendable {
    public var participants: [InvitationLinkPlan.Participant]
    /// The accounts of those who are in.
    public var joinedAccountIDs: Set<String>
    /// One-time links by participant.
    public var links: [String: URL]

    public init(participants: [InvitationLinkPlan.Participant], joinedAccountIDs: Set<String> = [], links: [String: URL] = [:]) {
        self.participants = participants
        self.joinedAccountIDs = joinedAccountIDs
        self.links = links
    }
}

/// What iCloud is asked about this person's own guest zones. Each call throws
/// ``PeopleSharingProblem/offline`` or `refused`, and returns only once iCloud
/// has saved the change.
@MainActor
public protocol GuestZoneCloud {
    func makeZone(id: String) async throws
    /// The zone-wide share, private, with nobody in it.
    func makeShare(id: String) async throws
    /// Adds the zone's only guest place, with a one-time link.
    func addGuestPlace(id: String) async throws -> GuestShare
    /// Nil when the zone or its share is gone for certain.
    func share(id: String) async throws -> GuestShare?
    /// Also done when there is none.
    func deleteZone(id: String) async throws
}

/// The ledgers of this person's guest zones, on disk.
@MainActor
public protocol GuestLedgerStore {
    /// The closed ones too; nil for one that cannot be read. Throws when none can.
    func all() throws -> [String: GuestLedger?]
    /// Adds to what is known, and returns once it is on disk.
    func save(_ ledger: GuestLedger, id: String) throws
}

/// The owner's side of a guest zone up to the moment somebody joins: the zone,
/// its link, and which chapters it holds. One zone never waits for another.
@MainActor
public final class GuestInvitations {
    /// Everything that belongs to one account. Asked for again after each
    /// wait: with another account, or none, nothing more is done.
    public struct Account {
        public var accountID: String
        public var folder: URL
        public var cloud: any GuestZoneCloud
        public var ledgers: any GuestLedgerStore
        /// The zone and its ledger are there: sync it.
        public var register: @MainActor (String) async -> Void
        /// This ledger changed on disk: work out anew what the zone holds.
        public var ledgerChanged: @MainActor (String) -> Void

        public init(
            accountID: String, folder: URL, cloud: any GuestZoneCloud, ledgers: any GuestLedgerStore,
            register: @escaping @MainActor (String) async -> Void, ledgerChanged: @escaping @MainActor (String) -> Void
        ) {
            self.accountID = accountID
            self.folder = folder
            self.cloud = cloud
            self.ledgers = ledgers
            self.register = register
            self.ledgerChanged = ledgerChanged
        }
    }

    private let account: @MainActor () -> Account?
    private let now: @MainActor () -> Date
    /// Zones a step runs for.
    private var busy = Set<String>()

    public init(account: @escaping @MainActor () -> Account?, now: @escaping @MainActor () -> Date = { .now }) {
        self.account = account
        self.now = now
    }

    /// Zones of this account that are there to sync: open, and not half made
    /// by this device. Not knowing which are half made hides nobody.
    public static func openZones(in account: Account) throws -> [String: GuestLedger?] {
        let begun: Set<String> = (try? GuestZoneIndex.load(accountFolder: account.folder).begun) ?? []
        return try account.ledgers.all().filter { (entry: (key: String, value: GuestLedger?)) -> Bool in
            let owner: String = entry.value?.ownerAccountID ?? account.accountID
            return !begun.contains(entry.key) && entry.value?.closedAt == nil && owner == account.accountID
        }
    }

    /// Whom these zones are for. One whose ledger cannot be read is listed
    /// too: somebody may be in it.
    public func people() throws -> [SharedPerson] {
        guard let account = account() else { return [] }
        let people: [SharedPerson] = try Self.openZones(in: account).map { (id: String, ledger: GuestLedger?) -> SharedPerson in
            let isWaiting: Bool = ledger.map { $0.guestAccountID == nil } ?? false
            return SharedPerson(
                id: .guest(id), state: isWaiting ? .waiting : .joined, accountID: ledger?.guestAccountID,
                tripIDs: ledger?.sharedTripIDs ?? [], since: ledger?.joinedAt
            )
        }
        return people.sorted { (a: SharedPerson, b: SharedPerson) -> Bool in
            let (left, right) = (a.since ?? .distantFuture, b.since ?? .distantFuture)
            return left == right ? "\(a.id)" < "\(b.id)" : left < right
        }
    }

    /// A zone and a link for one more person. It goes on when the page that
    /// asked is closed: the link is then in the list.
    public func makeLink(tripIDs: Set<String>) async throws -> SharingLink {
        try await Task { @MainActor () throws -> SharingLink in try await self.make(tripIDs: tripIDs) }.value
    }

    private func make(tripIDs: Set<String>) async throws -> SharingLink {
        let account = try current()
        let id = GuestZone.newID()
        busy.insert(id)
        defer { busy.remove(id) }
        // On disk before iCloud hears of the zone, so that a restart at any
        // point finds what is left of it.
        try kept { try note(begun: true, id, in: account) }
        do {
            // Offline it ends here, before there is a ledger.
            try await wait(account) { try await account.cloud.makeZone(id: id) }
            var ledger = GuestLedger(ownerAccountID: account.accountID)
            ledger.scope.record(tripIDs: tripIDs, shared: true, at: now())
            // Before anybody can join: the other devices never see a guest
            // zone of this account that nothing explains.
            try kept { try account.ledgers.save(ledger, id: id) }
            try await wait(account) { try await account.cloud.makeShare(id: id) }
            let share = try await wait(account) { try await account.cloud.addGuestPlace(id: id) }
            let url = try link(in: share, ledger: try open(id, in: account))
            try kept { try note(begun: false, id, in: account) }
            account.ledgerChanged(id)
            await account.register(id)
            return SharingLink(person: .guest(id), url: url)
        } catch {
            if (try? check(account)) != nil { await clear(id, in: account) }
            throw Self.problem(error)
        }
    }

    /// The link of a zone nobody joined yet, the same as before.
    public func linkAgain(id: String) async throws -> SharingLink {
        let account = try current()
        guard busy.insert(id).inserted else { throw PeopleSharingProblem.notReady }
        defer { busy.remove(id) }
        _ = try open(id, in: account)
        let share = try await wait(account) { try await account.cloud.share(id: id) }
        // It may have been closed while iCloud was asked.
        let ledger = try open(id, in: account)
        let seat = share.map { GuestSeat(participants: $0.participants, joinedAccountIDs: $0.joinedAccountIDs, ledger: ledger) }
        if ledger.guestAccountID == nil, seat == nil || seat == .new {
            // Half made and forgotten, or ended elsewhere: no link of it is out.
            try kept { try note(begun: true, id, in: account) }
            await clear(id, in: account)
        }
        guard let share else { throw PeopleSharingProblem.changed }
        return SharingLink(person: .guest(id), url: try link(in: share, ledger: ledger))
    }

    /// Needs no connection: the zone follows with the next sync.
    public func setTrip(_ tripID: String, shared: Bool, id: String) throws {
        let account = try current()
        var ledger = try open(id, in: account)
        guard ledger.sharedTripIDs.contains(tripID) != shared else { return }
        ledger.scope.record(tripID: tripID, shared: shared, at: now())
        try kept { try account.ledgers.save(ledger, id: id) }
        account.ledgerChanged(id)
    }

    /// After a start and after each sync: a zone whose link may have gone out
    /// stays, and what is left of any other goes. Without a connection it
    /// waits for the next time.
    public func finishBegun() async {
        guard let account = account(), let index = try? GuestZoneIndex.load(accountFolder: account.folder) else { return }
        for id in index.begun.sorted() where busy.insert(id).inserted {
            defer { busy.remove(id) }
            do {
                // Another step may have finished it while the last one was asked about.
                guard try GuestZoneIndex.load(accountFolder: account.folder).begun.contains(id) else { continue }
                let share = try await wait(account) { try await account.cloud.share(id: id) }
                let ledgers = try account.ledgers.all()
                if let row = ledgers[id] {
                    // One that cannot be read may say anything: later.
                    guard let ledger = row else { continue }
                    let seat = share.map { GuestSeat(participants: $0.participants, joinedAccountIDs: $0.joinedAccountIDs, ledger: ledger) }
                    var mayBeUsed = false
                    switch seat {
                    case .waiting, .taken: mayBeUsed = true
                    case .new, .closed, nil: break
                    }
                    if mayBeUsed {
                        try note(begun: false, id, in: account)
                        account.ledgerChanged(id)
                        await account.register(id)
                        try check(account)
                        continue
                    }
                }
                await clear(id, in: account)
            } catch {
                if (try? check(account)) == nil { return }
            }
        }
    }

    /// Closes what was begun and deletes its zone. It stays noted until iCloud
    /// has confirmed, so nothing is forgotten offline.
    private func clear(_ id: String, in account: Account) async {
        var isClosed = false
        do {
            if case .some(.some(var ledger)) = try account.ledgers.all()[id], ledger.closedAt == nil {
                ledger.close(at: now())
                try account.ledgers.save(ledger, id: id)
                account.ledgerChanged(id)
            }
            isClosed = true
        } catch {}
        do {
            // Also when the ledger could not be closed: then nobody can join.
            try await wait(account) { try await account.cloud.deleteZone(id: id) }
            if isClosed { try note(begun: false, id, in: account) }
        } catch {}
    }

    private func link(in share: GuestShare, ledger: GuestLedger) throws -> URL {
        let seat = GuestSeat(participants: share.participants, joinedAccountIDs: share.joinedAccountIDs, ledger: ledger)
        guard case .waiting(let place) = seat else { throw PeopleSharingProblem.changed }
        guard let url = share.links[place] else { throw PeopleSharingProblem.refused }
        return url
    }

    private func open(_ id: String, in account: Account) throws -> GuestLedger {
        let ledgers = try kept { try account.ledgers.all() }
        guard case .some(.some(let ledger)) = ledgers[id], ledger.closedAt == nil,
              ledger.ownerAccountID ?? account.accountID == account.accountID else { throw PeopleSharingProblem.changed }
        return ledger
    }

    private func note(begun: Bool, _ id: String, in account: Account) throws {
        var index = try GuestZoneIndex.load(accountFolder: account.folder)
        if begun { index.begun.insert(id) } else { index.begun.remove(id) }
        try index.save(accountFolder: account.folder)
    }

    private func current() throws -> Account {
        guard let account = account() else { throw PeopleSharingProblem.notReady }
        return account
    }

    private func check(_ before: Account) throws {
        // By path: a folder's URL may gain a slash once the folder exists.
        guard let account = account(), account.accountID == before.accountID, account.folder.path == before.folder.path else {
            throw PeopleSharingProblem.changed
        }
    }

    private func wait<Answer>(_ account: Account, for answer: @MainActor () async throws -> Answer) async throws -> Answer {
        do {
            let answer = try await answer()
            try check(account)
            return answer
        } catch {
            try check(account)
            throw error
        }
    }

    /// Something on this device could not be read or saved.
    private func kept<Answer>(_ work: () throws -> Answer) throws -> Answer {
        do { return try work() } catch { throw PeopleSharingProblem.notReady }
    }

    private static func problem(_ error: any Error) -> PeopleSharingProblem { error as? PeopleSharingProblem ?? .refused }
}
