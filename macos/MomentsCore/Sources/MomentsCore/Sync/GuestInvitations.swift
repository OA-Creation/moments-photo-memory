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
    /// Zones this person asked to end. One stays here until its ledger is
    /// closed, or until iCloud shows that it is still there after all.
    public var endings: [String: Ending] = [:]

    public struct Ending: Codable, Equatable, Sendable {
        /// Everyone seen in the zone. Once it is gone nothing else says so,
        /// so this only grows.
        public var accountIDs: Set<String> = []
        /// Only a link is taken back: not when somebody used it meanwhile.
        public var isWithdrawal: Bool
        /// iCloud was asked and gave no answer, and the person was told: it is
        /// shared as before, unless the zone is found gone.
        public var isUnanswered = false
    }

    /// What is being stopped now: nothing is sent there.
    public var stopping: Set<String> { Set(endings.filter { !$0.value.isUnanswered }.keys) }

    /// The zones this person is or was a guest in, by zone ID. One that ended
    /// stays: whose guest they ever were is never forgotten (``KnownGuests``).
    public var hosts: [String: Host] = [:]

    public struct Host: Codable, Equatable, Sendable {
        /// What CloudKit calls the zone's owner: its owner's account.
        public var zoneOwnerName: String
        public var accountID: String?
        public var since: Date?
        public var endedAt: Date?
        /// Chapters it brought, kept when the zone's folder is cleared: they
        /// stay its owner's while they are in the library (``keepChapters(accountFolder:)``).
        public var tripIDs: Set<String>?
        /// Since when nothing it brought is in the library any more
        /// (``GuestInvitations/clearEnded(remove:)``).
        public var clearedAt: Date?
        /// Of what it brought, what stays only because another zone holds it.
        var waitsFor: Set<SyncRecordKey>?

        public init(zoneOwnerName: String, accountID: String? = nil, since: Date? = nil, endedAt: Date? = nil) {
            self.zoneOwnerName = zoneOwnerName
            self.accountID = accountID
            self.since = since
            self.endedAt = endedAt
        }
    }

    public init() {}

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        begun = try values.decodeIfPresent(Set<String>.self, forKey: .begun) ?? []
        endings = try values.decodeIfPresent([String: Ending].self, forKey: .endings) ?? [:]
        hosts = try values.decodeIfPresent([String: Host].self, forKey: .hosts) ?? [:]
    }

    /// Someone else's zones left records on this device, and nothing says any
    /// more whose they are. Not saved: found anew each time.
    public private(set) var nameless: Set<String> = []

    private enum CodingKeys: String, CodingKey { case begun, endings, hosts }

    /// Everyone whose guest this person is or ever was.
    public var everyHost: Set<String> {
        hosts.values.reduce(into: Set<String>()) { (all: inout Set<String>, host: Host) in
            all.insert(host.zoneOwnerName)
            if let account = host.accountID { all.insert(account) }
        }
    }

    /// The zones' own folders also name their owners. A zone the index lost
    /// counts as joined until iCloud says otherwise, so that what came from it
    /// is never taken for this person's own.
    private func withLostHosts(accountFolder: URL) throws -> GuestZoneIndex {
        let guests: URL = Self.fileURL(accountFolder: accountFolder).deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: guests.path) else { return self }
        var index = self
        for name in try FileManager.default.contentsOfDirectory(atPath: guests.path) where name.hasPrefix("from-") {
            let id = String(name.dropFirst("from-".count))
            guard hosts[id] == nil, GuestZone.id(fromZoneName: GuestZone.zoneName(for: id)) != nil else { continue }
            let state = try SyncStateStore(folder: GuestZone.engineFolder(accountFolder: accountFolder, id: id, owned: false))
            if let owner = state.loadSettings().zoneOwnerName {
                index.hosts[id] = Host(zoneOwnerName: owner)
            } else if !state.allBaseKeys().isEmpty {
                index.nameless.insert(id)
            }
        }
        return index
    }

    /// Before the folders of others' zones are cleared: what they say about
    /// whose chapters are whose goes into the index.
    public static func keepChapters(accountFolder: URL) throws {
        var index = try load(accountFolder: accountFolder)
        // Records that nobody can be named for: their folder is the only sign of them.
        guard index.nameless.isEmpty else { throw PeopleSharingProblem.notReady }
        for (id, host) in index.hosts {
            index.hosts[id]?.tripIDs = try host.chapters(id: id, accountFolder: accountFolder)
        }
        if !index.hosts.isEmpty { try index.save(accountFolder: accountFolder) }
    }

    /// Before a backup takes the library's place, and the zones' folders are
    /// emptied for it: it may bring back what was cleared, so that counts as
    /// not cleared, and the chapters say what came from whom.
    static func libraryIsReplaced(accountFolder: URL) throws {
        var index = try load(accountFolder: accountFolder)
        for (id, host) in index.hosts {
            index.hosts[id]?.tripIDs = try host.chapters(id: id, accountFolder: accountFolder)
            index.hosts[id]?.clearedAt = nil
            index.hosts[id]?.waitsFor = nil
        }
        if !index.hosts.isEmpty { try index.save(accountFolder: accountFolder) }
    }

    public static func fileURL(accountFolder: URL) -> URL {
        accountFolder.appendingPathComponent("guests", isDirectory: true).appendingPathComponent("index.json")
    }

    /// Throws when the file cannot be read now, so it is not taken for empty
    /// and written over. A damaged one is put aside, or nobody could be
    /// invited again; ``GuestInvitations/linkAgain(id:)`` and the zones' folders
    /// find what it knew.
    public static func load(accountFolder: URL) throws -> GuestZoneIndex {
        let url = fileURL(accountFolder: accountFolder)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return try GuestZoneIndex().withLostHosts(accountFolder: accountFolder)
        }
        let data = try Data(contentsOf: url)
        if let index = try? JSONDecoder().decode(GuestZoneIndex.self, from: data) {
            return try index.withLostHosts(accountFolder: accountFolder)
        }
        let aside = url.deletingLastPathComponent().appendingPathComponent("index-damaged-\(UUID().uuidString).json")
        try FileManager.default.moveItem(at: url, to: aside)
        return try GuestZoneIndex().withLostHosts(accountFolder: accountFolder)
    }

    public func save(accountFolder: URL) throws {
        let url = Self.fileURL(accountFolder: accountFolder)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}

extension GuestZoneIndex.Host {
    /// The chapters known to have come from this zone, `id`.
    public func chapters(id: String, accountFolder: URL) throws -> Set<String> {
        let folder: URL = GuestZone.engineFolder(accountFolder: accountFolder, id: id, owned: false)
        guard FileManager.default.fileExists(atPath: folder.path) else { return tripIDs ?? [] }
        let keys: [SyncRecordKey] = try SyncStateStore(folder: folder).allBaseKeys()
        return (tripIDs ?? []).union(keys.filter { $0.type == .trip }.map(\.id))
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

    /// The guest zones of this account, whether or not a ledger tells of them.
    func ownZones() async throws -> Set<String>
    /// The chapters one of them holds.
    func tripIDs(id: String) async throws -> Set<String>
    /// The zones of others this account is a guest in.
    func joinedZones() async throws -> [String: GuestZoneIndex.Host]
    /// Whether that zone, or this person's place in it, is gone for certain.
    func isGone(id: String, host: GuestZoneIndex.Host) async throws -> Bool
    /// Takes this account out of that zone. Also done when it is out already.
    func leaveZone(id: String, host: GuestZoneIndex.Host) async throws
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
        /// Stops syncing this zone alone, keeping its queue and how far it got.
        public var stopSyncing: @MainActor (String) async -> Void = { _ in }
        /// The same for a zone this person is a guest in.
        public var stopSyncingHost: @MainActor (_ id: String, _ host: GuestZoneIndex.Host) async -> Void = { _, _ in }
        /// Syncs such a zone again, and reads it at once: it may be gone.
        public var syncHost: @MainActor (String) async -> Void = { _ in }
        /// Sends nothing more to this zone, or does again: its guest is out.
        public var holdSends: @MainActor (_ id: String, _ isHeld: Bool) async -> Void = { _, _ in }
        /// Whether a read of the zone that began after sends were held reached
        /// the end, and nothing in it is missing here.
        public var wasReadWhileHeld: @MainActor (String) async -> Bool = { _ in false }
        /// Reads the zones once more: at once, later each time it did not help.
        public var readAgain: @MainActor (_ tries: Int) -> Void = { _ in }
        /// Who is in `moments-shared` for all that is known here, and since
        /// when it is shared.
        public var first: @MainActor () -> (accountID: String, since: Date)? = { nil }
        /// Whether iCloud has this account in this person's `moments-shared` now.
        public var isFirst: @MainActor (String) async throws -> Bool
        /// Joins what was decided for another link of theirs into it, each
        /// decision with its date; returns once that is on disk.
        public var addToFirst: @MainActor (OwnerSharingScopeLedger) throws -> Void

        public init(
            accountID: String, folder: URL, cloud: any GuestZoneCloud, ledgers: any GuestLedgerStore,
            register: @escaping @MainActor (String) async -> Void, ledgerChanged: @escaping @MainActor (String) -> Void,
            isFirst: @escaping @MainActor (String) async throws -> Bool = { _ in false },
            addToFirst: @escaping @MainActor (OwnerSharingScopeLedger) throws -> Void = { _ in }
        ) {
            self.accountID = accountID
            self.folder = folder
            self.cloud = cloud
            self.ledgers = ledgers
            self.register = register
            self.ledgerChanged = ledgerChanged
            self.isFirst = isFirst
            self.addToFirst = addToFirst
        }
    }

    let account: @MainActor () -> Account?
    let now: @MainActor () -> Date
    /// Zones a step runs for.
    var busy = Set<String>()
    /// Zones of this account in iCloud that no ledger tells of. They are only
    /// listed: never deleted here, and nothing is sent to them.
    var unexplained: (accountID: String, people: [SharedPerson])?
    /// Zones whose guest iCloud no longer has in, and how often their last
    /// words were asked for.
    var leaving: [String: Int] = [:]

    public init(account: @escaping @MainActor () -> Account?, now: @escaping @MainActor () -> Date = { .now }) {
        self.account = account
        self.now = now
    }

    /// Zones of this account that are there to sync: open, not half made by
    /// this device and not being stopped. Not knowing which are hides nobody.
    public static func openZones(in account: Account) throws -> [String: GuestLedger?] {
        let index: GuestZoneIndex? = try? GuestZoneIndex.load(accountFolder: account.folder)
        let begun: Set<String> = (index?.begun ?? []).union(index?.stopping ?? [])
        return try account.ledgers.all().filter { (entry: (key: String, value: GuestLedger?)) -> Bool in
            let owner: String = entry.value?.ownerAccountID ?? account.accountID
            return !begun.contains(entry.key) && entry.value?.closedAt == nil && owner == account.accountID
        }
    }

    /// Whether ``people()`` can name everyone now.
    public var isReadable: Bool {
        guard let account = account() else { return false }
        return (try? account.ledgers.all()) != nil && (try? GuestZoneIndex.load(accountFolder: account.folder)) != nil
    }

    /// Whom these zones are for. One whose ledger cannot be read is listed
    /// too: somebody may be in it.
    public func people() throws -> [SharedPerson] {
        guard let account = account() else { return [] }
        let people: [SharedPerson] = try guests(in: account)
        // A zone somebody opened to this person, and what only iCloud knows of.
        let index: GuestZoneIndex? = try? GuestZoneIndex.load(accountFolder: account.folder)
        let hosts: [SharedPerson] = (index?.hosts ?? [:]).filter { $0.value.endedAt == nil }.map { (id: String, host: GuestZoneIndex.Host) -> SharedPerson in
            // Their zone tells which chapters.
            SharedPerson(
                id: .host(id), state: .joined, isMine: false,
                accountID: host.accountID ?? host.zoneOwnerName, knowsTrips: false, since: host.since
            )
        }
        var others: [SharedPerson] = []
        if let unexplained, unexplained.accountID == account.accountID {
            let stopping: Set<String> = index?.stopping ?? []
            let known: Set<SharedPerson.ID> = Set(try account.ledgers.all().keys.map { (id: String) -> SharedPerson.ID in .guest(id) })
            others = unexplained.people.filter { (person: SharedPerson) -> Bool in !known.contains(person.id) }
                .map { (person: SharedPerson) -> SharedPerson in
                    guard case .guest(let id) = person.id, stopping.contains(id) else { return person }
                    var person = person
                    person.state = .closing
                    return person
                }
        }
        return (people + hosts + others).sorted { (a: SharedPerson, b: SharedPerson) -> Bool in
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
            var ledger = GuestLedger(ownerAccountID: account.accountID, madeAt: now())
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
            // Another device may be making it right now, and is about to show
            // its link: cleared here, that link would lead nowhere.
            guard !ledger.isBeingMade(at: now()) else { throw PeopleSharingProblem.notReady }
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
        // Nothing new for somebody who left.
        guard leaving[id] == nil else { throw PeopleSharingProblem.changed }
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
                    // Its guest left, and that was not on disk yet.
                    if ledger.closedAt == nil, ledger.guestAccountID != nil, let share, share.joinedAccountIDs.isEmpty,
                       !share.participants.contains(where: { !$0.isOwner && $0.hasAccepted }) {
                        leaving[id] = leaving[id] ?? 0
                        mayBeUsed = true
                    }
                    // Who got in is never forgotten, also when the zone goes at once.
                    if seat == .closed, let joined = share?.joinedAccountIDs, !joined.isSubset(of: ledger.everyoneEverIn) {
                        var ledger = ledger
                        for account in joined.sorted() { ledger.join(accountID: account, at: now()) }
                        ledger.close(at: now())
                        try account.ledgers.save(ledger, id: id)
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
    func clear(_ id: String, in account: Account) async {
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

    func open(_ id: String, in account: Account) throws -> GuestLedger {
        let ledgers = try kept { try account.ledgers.all() }
        guard case .some(.some(let ledger)) = ledgers[id], ledger.closedAt == nil,
              ledger.ownerAccountID ?? account.accountID == account.accountID,
              try !kept({ try GuestZoneIndex.load(accountFolder: account.folder) }).stopping.contains(id)
        else { throw PeopleSharingProblem.changed }
        return ledger
    }

    func note(begun: Bool, _ id: String, in account: Account) throws {
        var index = try GuestZoneIndex.load(accountFolder: account.folder)
        if begun { index.begun.insert(id) } else { index.begun.remove(id) }
        try index.save(accountFolder: account.folder)
    }

    func current() throws -> Account {
        guard let account = account() else { throw PeopleSharingProblem.notReady }
        return account
    }

    func check(_ before: Account) throws {
        // By path: a folder's URL may gain a slash once the folder exists.
        guard let account = account(), account.accountID == before.accountID, account.folder.path == before.folder.path else {
            throw PeopleSharingProblem.changed
        }
    }

    func wait<Answer>(_ account: Account, for answer: @MainActor () async throws -> Answer) async throws -> Answer {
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
    func kept<Answer>(_ work: () throws -> Answer) throws -> Answer {
        do { return try work() } catch { throw PeopleSharingProblem.notReady }
    }

    static func problem(_ error: any Error) -> PeopleSharingProblem { error as? PeopleSharingProblem ?? .refused }
}
