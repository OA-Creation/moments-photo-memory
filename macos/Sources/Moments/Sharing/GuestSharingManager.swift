// high-risk: sharing: the zones and links of each person shared with, in iCloud and on this device
import CloudKit
import Foundation
import MomentsCore
import Observation
import SwiftData

/// What ``GuestInvitations`` asks iCloud, in the account's private database.
@MainActor
struct LiveGuestZoneCloud: GuestZoneCloud {
    let container: CKContainer

    static func zoneID(_ id: String) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: GuestZone.zoneName(for: id), ownerName: CKCurrentUserDefaultName)
    }

    func makeZone(id: String) async throws {
        try await asked {
            guard SharingController.mayMakeOneTimeLinks else { throw SharingError.notReady }
            let zone = CKRecordZone(zoneID: Self.zoneID(id))
            let saved = try await container.privateCloudDatabase.modifyRecordZones(saving: [zone], deleting: [])
            if case .failure(let error)? = saved.saveResults[zone.zoneID] { throw error }
        }
    }

    func makeShare(id: String) async throws {
        try await asked {
            let share = CKShare(recordZoneID: Self.zoneID(id))
            share[CKShare.SystemFieldKey.title] = String(localized: "Our memories") as NSString
            share.publicPermission = .none
            _ = try await save(share)
        }
    }

    func addGuestPlace(id: String) async throws -> GuestShare {
        try await asked {
            // Only a share just made: a second place would let a second person in.
            guard let share = try await savedShare(id), share.participants.allSatisfy({ $0.role == .owner }) else {
                throw PeopleSharingProblem.changed
            }
            share.addParticipant(try SharingController.newOneTimePlace())
            return GuestShare(try await save(share))
        }
    }

    func share(id: String) async throws -> GuestShare? {
        try await asked {
            do {
                return try await savedShare(id).map { (share: CKShare) -> GuestShare in GuestShare(share) }
            } catch where SharingController.meansShareIsGone(error, in: Self.zoneID(id)) {
                return nil
            }
        }
    }

    func deleteZone(id: String) async throws {
        try await asked {
            let zoneID = Self.zoneID(id)
            do {
                let deleted = try await container.privateCloudDatabase.modifyRecordZones(saving: [], deleting: [zoneID])
                if case .failure(let error)? = deleted.deleteResults[zoneID] { throw error }
            } catch where SharingController.meansShareIsGone(error, in: zoneID) {
                return
            }
        }
    }

    func ownZones() async throws -> Set<String> {
        try await asked {
            let zones: [CKRecordZone] = try await container.privateCloudDatabase.allRecordZones()
            return Set(zones.compactMap { GuestZone.id(fromZoneName: $0.zoneID.zoneName) })
        }
    }

    func tripIDs(id: String) async throws -> Set<String> {
        try await asked {
            try await SharingController.fetchSharedTripIDs(in: container.privateCloudDatabase, zoneID: Self.zoneID(id)) ?? []
        }
    }

    func joinedZones() async throws -> [String: GuestZoneIndex.Host] {
        try await asked {
            var hosts: [String: GuestZoneIndex.Host] = [:]
            for zone in try await container.sharedCloudDatabase.allRecordZones() {
                guard let id = GuestZone.id(fromZoneName: zone.zoneID.zoneName),
                      let share = try await sharedShare(in: zone.zoneID) else { continue }
                hosts[id] = GuestZoneIndex.Host(
                    zoneOwnerName: zone.zoneID.ownerName,
                    accountID: share.owner.userIdentity.userRecordID?.recordName, since: share.creationDate)
            }
            return hosts
        }
    }

    func isGone(id: String, host: GuestZoneIndex.Host) async throws -> Bool {
        try await asked {
            let zoneID = CKRecordZone.ID(zoneName: GuestZone.zoneName(for: id), ownerName: host.zoneOwnerName)
            return try await sharedShare(in: zoneID) == nil
        }
    }

    /// Deleting the share from the shared database only takes this account out.
    func leaveZone(id: String, host: GuestZoneIndex.Host) async throws {
        try await asked {
            let zoneID = CKRecordZone.ID(zoneName: GuestZone.zoneName(for: id), ownerName: host.zoneOwnerName)
            let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
            do {
                _ = try await container.sharedCloudDatabase.deleteRecord(withID: shareID)
            } catch where SharingController.meansShareIsGone(error, in: zoneID) {
                return
            }
        }
    }

    /// Somebody else's zone. Nil when it, or this person's place in it, is gone.
    private func sharedShare(in zoneID: CKRecordZone.ID) async throws -> CKShare? {
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        do {
            return try await container.sharedCloudDatabase.record(for: shareID) as? CKShare
        } catch where SharingController.meansShareIsGone(error, in: zoneID) {
            return nil
        }
    }

    private func savedShare(_ id: String) async throws -> CKShare? {
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: Self.zoneID(id))
        return try await container.privateCloudDatabase.record(for: shareID) as? CKShare
    }

    private func save(_ share: CKShare) async throws -> CKShare {
        let saved = try await container.privateCloudDatabase.modifyRecords(saving: [share], deleting: [])
        switch saved.saveResults[share.recordID] {
        case .success(let record)?: return record as? CKShare ?? share
        case .failure(let error)?: throw error
        case nil: throw PeopleSharingProblem.refused
        }
    }

    private func asked<Answer>(_ work: () async throws -> Answer) async throws -> Answer {
        do {
            return try await work()
        } catch {
            if !(error is PeopleSharingProblem) { MomentsLog.error(.sharing, "guest-zone-request-failed", error: error) }
            throw PeopleSharingProblem(error)
        }
    }
}

extension GuestShare {
    init(_ share: CKShare) {
        let joined: [String] = share.participants.compactMap { (participant: CKShare.Participant) -> String? in
            guard participant.role != .owner, participant.acceptanceStatus == .accepted else { return nil }
            return participant.userIdentity.userRecordID?.recordName
        }
        var links: [String: URL] = [:]
        for participant in share.participants where participant.role != .owner {
            links[participant.participantID] = share.oneTimeLink(ofParticipant: participant.participantID)
        }
        self.init(participants: share.planned(joinedBefore: []), joinedAccountIDs: Set(joined), links: links)
    }
}

extension PeopleSharingProblem {
    init(_ error: any Error) {
        if let problem = error as? PeopleSharingProblem {
            self = problem
        } else if error is CancellationError {
            self = .changed
        } else if error is SharingError {
            self = .notReady
        } else {
            self = SharingController.exitAnswer(for: error) == .offline ? .offline : .refused
        }
    }
}

/// The ledgers in the library.
@MainActor
struct StoredGuestLedgers: GuestLedgerStore {
    let container: ModelContainer

    func all() throws -> [String: GuestLedger?] {
        var ledgers: [String: GuestLedger?] = [:]
        for row in CrossDeviceSyncKeys.allGuestLedgers(from: container) {
            // Its answer when the library itself could not be read.
            if row.id.isEmpty { throw PeopleSharingProblem.notReady }
            ledgers.updateValue(row.ledger, forKey: row.id)
        }
        return ledgers
    }

    func save(_ ledger: GuestLedger, id: String) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        try CrossDeviceSyncKeys.saveGuestLedger(ledger, id: id, in: context)
        try context.save()
    }
}

/// What the pages use: the person in `moments-shared`, through
/// ``SharingController`` as before, and everyone with a zone of their own.
@MainActor
@Observable
final class GuestSharingManager: PeopleSharing {
    @ObservationIgnored private weak var controller: SharingController?
    @ObservationIgnored private let invitations: GuestInvitations
    @ObservationIgnored private let isEnabled: @MainActor () -> Bool
    private var guests: [SharedPerson] = []
    private var hasReadGuests = false
    /// What the engines tell of each zone. Anew with them.
    private var zones: [SharedPerson.ID: Zone] = [:]
    private(set) var invitation: OpenedInvitation?
    @ObservationIgnored private var openedLink: (invitation: SharingController.IncomingInvitation, metadata: CKShare.Metadata?)?

    private struct Zone {
        var tripIDs: Set<String>?
        var sync: SharedPerson.Sync?
    }

    /// Told by the engines and not settled yet, for lack of a connection say.
    @ObservationIgnored private var changedShares = Set<String>()
    /// The engines tell of a changed share once. After a start, and when they
    /// were made anew, it may have been missed, so every share is read.
    @ObservationIgnored private var readsEveryShare = true
    @ObservationIgnored private var endedZones = Set<SharedPerson.ID>()
    /// Zones the engines took for gone though they are there, and when they
    /// were last started anew for that.
    @ObservationIgnored private var triedAgain: [SharedPerson.ID: Date] = [:]
    /// When iCloud was last asked for zones other devices joined or made.
    @ObservationIgnored private var lookedAt: Date?
    @ObservationIgnored private var isJoiningFirst = false
    @ObservationIgnored private var isSettling = false
    @ObservationIgnored private var settlesAgain = false

    init(
        controller: SharingController, account: @escaping @MainActor () -> GuestInvitations.Account?,
        isEnabled: @escaping @MainActor () -> Bool
    ) {
        self.controller = controller
        self.isEnabled = isEnabled
        invitations = GuestInvitations(account: account)
    }

    var people: [SharedPerson] {
        [controller?.firstPerson].compactMap { $0 } + guests.map { (person: SharedPerson) -> SharedPerson in
            var person = person
            let zone: Zone? = zones[person.id]
            person.sync = zone?.sync
            // What this person shares is in the ledger; what they were given, in the zone.
            if !person.isMine {
                person.tripIDs = zone?.tripIDs ?? []
                person.knowsTrips = zone?.tripIDs != nil
            }
            return person
        }
    }
    /// Until iCloud was asked for the role, the first person is missing too.
    var isListRead: Bool { hasReadGuests && controller.map { $0.phase != .checking } ?? false }
    var canInvite: Bool { isEnabled() }
    private(set) var hasEveryOwnChapter = false

    /// The ledgers may have changed, here or on another device.
    func reload() {
        let isReadable: Bool = invitations.isReadable
        if hasReadGuests != isReadable { hasReadGuests = isReadable }
        let wasRead: Bool = controller?.ownZoneWasRead == true
        if hasEveryOwnChapter != wasRead { hasEveryOwnChapter = wasRead }
        // What cannot be read now stays as it was shown last.
        guard let found = try? invitations.people(), found != guests else { return }
        guests = found
    }

    // MARK: What the engines tell

    func note(trips: Set<String>, for person: SharedPerson.ID) {
        if zones[person]?.tripIDs != trips { zones[person, default: Zone()].tripIDs = trips }
    }

    func note(status: CloudSyncEngine.Status, for person: SharedPerson.ID) {
        let sync = SharedPerson.Sync(status)
        if zones[person]?.sync != sync { zones[person, default: Zone()].sync = sync }
    }

    /// Between two pairs of engines: see ``GuestInvitations/clearEnded(remove:)``.
    /// Then also the pictures made for zones of this person's that are closed.
    /// What a guest's zone brought stays with their photos.
    func clearEnded(in container: ModelContainer, previews: SharedPreviewFiles, withHosts: Bool) {
        for id in invitations.closedOwnZones() {
            do { try MadePictures.remove(zoneID: id, in: previews) } catch {
                MomentsLog.error(.sharing, "made-pictures-not-removed", error: error)
            }
        }
        guard withHosts else { return }
        invitations.clearEnded { (zone: EndedHostZone) throws -> Set<SyncRecordKey> in
            do { return try zone.remove(from: container, previews: previews) } catch {
                MomentsLog.error(.sharing, "ended-zone-not-cleared", error: error)
                throw error
            }
        }
    }

    func enginesChanged() {
        zones = [:]
        hasEveryOwnChapter = false
        readsEveryShare = true
    }

    /// The account is gone: nothing said about its zones holds for the next.
    func forgetZones() {
        zones = [:]
        hasEveryOwnChapter = false
        dismissInvitation()
        readsEveryShare = true
        changedShares = []
        endedZones = []
        triedAgain = [:]
        lookedAt = nil
        reload()
    }

    func happened(_ event: GuestZoneEvent, to person: SharedPerson.ID) async {
        switch (event, person) {
        case (.shareChanged, .guest(let id)): changedShares.insert(id)
        // Who else is in somebody else's zone is not this person's matter.
        case (.shareChanged, _): return
        case (.ended, _): endedZones.insert(person)
        }
        await settle()
    }

    /// After the account was loaded, after each pass and when an engine tells
    /// of something: brings the ledgers, the list and the engines in line with
    /// iCloud. What could not be asked now is asked the next time.
    func settle() async {
        settlesAgain = true
        guard !isSettling else { return }
        isSettling = true
        defer { isSettling = false }
        while settlesAgain {
            settlesAgain = false
            await settleOnce()
        }
    }

    private func settleOnce() async {
        reload()
        await invitations.finishBegun()
        await invitations.finishStopping()
        guard let controller, !guests.isEmpty || controller.mayHaveMorePeople else { return reload() }
        var changed = changedShares
        changedShares = []
        if readsEveryShare, hasReadGuests {
            readsEveryShare = false
            for case .guest(let id) in guests.map(\.id) { changed.insert(id) }
        }
        changedShares.formUnion(await invitations.readSeats(changed: changed))
        var restarts = false
        for person in endedZones {
            let isGone: Bool?
            switch person {
            case .guest(let id): isGone = await invitations.zoneEnded(id: id)
            case .host(let id): isGone = await invitations.hostEnded(id: id)
            case .first: isGone = true
            }
            if isGone == false { continue }
            // There after all, its slot stands still until the engines start
            // anew: not at once each time, but always in the end.
            if isGone == nil {
                if let last = triedAgain[person], last.timeIntervalSinceNow > -600 { continue }
                triedAgain[person] = .now
                restarts = true
            }
            endedZones.remove(person)
        }
        if lookedAt.map({ $0.timeIntervalSinceNow < -600 }) ?? true {
            let knowsOwnZone: Bool = controller.knowsOwnZone
            do {
                try await invitations.findZones(ownZoneWasRead: knowsOwnZone)
                // Until the own zone was read, only one side could be looked at.
                if knowsOwnZone { lookedAt = .now }
            } catch {
                MomentsLog.error(.sharing, "guest-zones-not-found", error: error)
            }
        }
        reload()
        await controller.matchGuestZones(restarting: restarts)
    }

    func makeLink(tripIDs: Set<String>) async throws -> SharingLink {
        guard isEnabled(), let controller else { throw PeopleSharingProblem.unavailable }
        // Today's zone is for the first person: also an older version can join it.
        if let url = try await controller.linkForNewFirstPerson(tripIDs: tripIDs) {
            return SharingLink(person: .first, url: url)
        }
        guard controller.canShareWithMorePeople else { throw PeopleSharingProblem.notReady }
        defer { reload() }
        return try await invitations.makeLink(tripIDs: tripIDs)
    }

    func linkAgain(for person: SharedPerson.ID) async throws -> SharingLink {
        switch person {
        case .first:
            guard let controller, controller.firstPerson?.state == .waiting else { throw PeopleSharingProblem.changed }
            return SharingLink(person: .first, url: try await controller.firstPersonLink(tripIDs: []))
        case .guest(let id):
            defer { reload() }
            return try await invitations.linkAgain(id: id)
        case .host:
            throw PeopleSharingProblem.changed
        }
    }

    func setTrip(_ tripID: String, shared: Bool, with person: SharedPerson.ID) throws {
        switch person {
        case .first:
            guard let controller, let first = controller.firstPerson, first.isMine, first.state != .closing, first.state != .left else {
                throw PeopleSharingProblem.changed
            }
            guard controller.setTripIfKept(tripID, shared: shared) else { throw PeopleSharingProblem.notReady }
        case .guest(let id):
            defer { reload() }
            try invitations.setTrip(tripID, shared: shared, id: id)
        case .host:
            throw PeopleSharingProblem.changed
        }
    }

    // MARK: Joining

    /// Only kept: the person says whether to join. One already joined shows in the list.
    func opened(_ link: SharingController.IncomingInvitation, metadata: CKShare.Metadata?, id: String) {
        reload()
        guard !guests.contains(where: { $0.id == .host(id) }) else { return }
        openedLink = (link, metadata)
        invitation = OpenedInvitation(id: id, ownerAccountID: link.ownerAccountID)
    }

    func dismissInvitation() {
        invitation = nil
        openedLink = nil
    }

    func join(_ invitation: OpenedInvitation) async throws {
        guard isEnabled(), let controller else { throw PeopleSharingProblem.unavailable }
        guard self.invitation == invitation, let link = openedLink else { throw PeopleSharingProblem.changed }
        if invitation.isFirst { return try await joinFirst(invitation, link, controller) }
        // Their zone waits for this person's own zone, so without it nothing would come.
        guard controller.canShareWithMorePeople else { throw PeopleSharingProblem.notReady }
        guard !controller.isThisPerson(invitation.ownerAccountID) else { throw PeopleSharingProblem.changed }
        let host = GuestZoneIndex.Host(zoneOwnerName: link.invitation.zoneOwnerName, accountID: invitation.ownerAccountID, since: .now)
        try await invitations.join(id: invitation.id, host: host) {
            do { try await controller.acceptGuestShare(link.metadata) } catch { throw PeopleSharingProblem(error) }
        }
        if self.invitation == invitation { dismissInvitation() }
        reload()
        await controller.matchGuestZones()
    }

    /// Today's way of joining, once the person said so.
    private func joinFirst(
        _ invitation: OpenedInvitation, _ link: (invitation: SharingController.IncomingInvitation, metadata: CKShare.Metadata?),
        _ controller: SharingController
    ) async throws {
        guard !isJoiningFirst, controller.joining != .inProgress else { throw PeopleSharingProblem.notReady }
        isJoiningFirst = true
        defer { isJoiningFirst = false }
        let outcome = await controller.accept(link.invitation, metadata: link.metadata, isConfirmed: true)
        if outcome == .failedPartnerShare {
            // The page says it, and the link stays for another try.
            controller.dismissJoinFailure()
            throw controller.joinProblem ?? .refused
        }
        if self.invitation == invitation { dismissInvitation() }
        reload()
        // Why one who shares their own chapters can't join is told by `joining`.
        guard outcome == .acceptedPartnerShare else { throw PeopleSharingProblem.changed }
    }

    // MARK: Ending, also with the flag off

    func withdraw(_ person: SharedPerson.ID) async throws {
        switch person {
        case .first:
            guard let controller, controller.firstPerson?.state == .waiting else { throw PeopleSharingProblem.changed }
            // Whoever just joined stays, and the list says so after the next sync.
            if try await controller.firstPersonIsIn() {
                controller.scheduleSync(after: 0, readZone: true)
                throw PeopleSharingProblem.changed
            }
            try await controller.stopSharingWithFirstPerson()
        case .guest(let id):
            defer { reload() }
            try await invitations.withdraw(id: id)
        case .host:
            throw PeopleSharingProblem.changed
        }
    }

    func stop(with person: SharedPerson.ID) async throws {
        switch person {
        case .first:
            guard let controller else { throw PeopleSharingProblem.notReady }
            try await controller.stopSharingWithFirstPerson()
        case .guest(let id):
            defer { reload() }
            try await invitations.stop(id: id)
        case .host:
            throw PeopleSharingProblem.changed
        }
    }

    /// Always a zone of their own: a link says nothing about who opens it, and
    /// today's share still holds what the person before was shown.
    func newLink(for person: SharedPerson.ID) async throws -> SharingLink {
        guard isEnabled(), let controller else { throw PeopleSharingProblem.unavailable }
        guard controller.canShareWithMorePeople else { throw PeopleSharingProblem.notReady }
        defer { reload() }
        switch person {
        case .first:
            guard let first = controller.firstPerson, first.state == .left else { throw PeopleSharingProblem.changed }
            return try await invitations.makeLink(tripIDs: first.tripIDs)
        case .guest(let id):
            return try await invitations.newLink(id: id)
        case .host:
            throw PeopleSharingProblem.changed
        }
    }

    func unsentChanges(for person: SharedPerson.ID) async -> Int? {
        guard let controller else { return nil }
        switch person {
        case .first: return controller.firstPerson?.isMine == false ? await controller.unsentChanges() : 0
        case .guest: return 0
        case .host(let id): return await controller.unsentChanges(toHost: id)
        }
    }

    func leave(_ person: SharedPerson.ID, sendingFirst: Bool) async throws {
        guard let controller else { throw PeopleSharingProblem.notReady }
        switch person {
        case .first:
            try await controller.leaveFirstPerson(sendingFirst: sendingFirst)
        case .guest:
            throw PeopleSharingProblem.changed
        case .host(let id):
            defer { reload() }
            do {
                let send: @MainActor () async -> Int? = { await controller.sendToHost(id) }
                try await invitations.leave(id: id, sendFirst: sendingFirst ? send : nil)
            } catch PeopleSharingProblem.changed {
                // Its owner may have ended it meanwhile: the list says so at once.
                await settle()
                throw PeopleSharingProblem.changed
            }
            reload()
            // The engines are made anew, and what the zone brought goes.
            await controller.matchGuestZones()
        }
    }
}

extension SharedPerson.Sync {
    init(_ status: CloudSyncEngine.Status) {
        self.init(
            isSyncing: status.isSyncing, pendingCount: status.pendingCount,
            isStorageFull: status.storageFull, trouble: status.trouble, hasSynced: status.lastSync != nil,
            needsUpdate: status.needsUpdate
        )
    }
}
