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
            let guest = CKShare.Participant.oneTimeURLParticipant()
            guest.permission = .readWrite
            share.addParticipant(guest)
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

    init(
        controller: SharingController, account: @escaping @MainActor () -> GuestInvitations.Account?,
        isEnabled: @escaping @MainActor () -> Bool
    ) {
        self.controller = controller
        self.isEnabled = isEnabled
        invitations = GuestInvitations(account: account)
    }

    var people: [SharedPerson] { [controller?.firstPerson].compactMap { $0 } + guests }
    var canInvite: Bool { isEnabled() }
    var invitation: OpenedInvitation? { nil }

    /// The ledgers may have changed, here or on another device.
    func reload() {
        // What cannot be read now stays as it was shown last.
        guard let found = try? invitations.people(), found != guests else { return }
        guests = found
    }

    /// After the account was loaded, and after each pass.
    func finishBegun() async {
        reload()
        await invitations.finishBegun()
        reload()
    }

    func makeLink(tripIDs: Set<String>) async throws -> SharingLink {
        guard isEnabled(), let controller else { throw PeopleSharingProblem.unavailable }
        // Today's zone is for the first person: also an older version can join it.
        if controller.mayInviteFirstPerson {
            return SharingLink(person: .first, url: try await controller.firstPersonLink(tripIDs: tripIDs))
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
            guard let controller, let first = controller.firstPerson, first.isMine, first.state != .closing else {
                throw PeopleSharingProblem.changed
            }
            controller.setTrip(tripID, shared: shared)
        case .guest(let id):
            defer { reload() }
            try invitations.setTrip(tripID, shared: shared, id: id)
        case .host:
            throw PeopleSharingProblem.changed
        }
    }

    // Joining comes with PR 3b, ending with PR 4.
    func join(_ invitation: OpenedInvitation) async throws { throw PeopleSharingProblem.unavailable }
    func dismissInvitation() {}
    func withdraw(_ person: SharedPerson.ID) async throws { throw PeopleSharingProblem.unavailable }
    func stop(with person: SharedPerson.ID) async throws { throw PeopleSharingProblem.unavailable }
    func unsentChanges(for person: SharedPerson.ID) async -> Int { 0 }
    func leave(_ person: SharedPerson.ID, sendingFirst: Bool) async throws { throw PeopleSharingProblem.unavailable }
    func newLink(for person: SharedPerson.ID) async throws -> SharingLink { throw PeopleSharingProblem.unavailable }
}

extension SharedPerson.Sync {
    init(_ status: CloudSyncEngine.Status) {
        self.init(
            isSyncing: status.isSyncing, pendingCount: status.pendingCount,
            isStorageFull: status.storageFull, trouble: status.trouble
        )
    }
}
