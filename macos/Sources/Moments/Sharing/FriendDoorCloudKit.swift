// high-risk: sharing: tells the starter who asks to join, and lets them in or not
import CloudKit
import Foundation
import MomentsCore
import os

/// The iCloud side of `FriendDoor`. Not used by either app yet.
struct FriendDoorCloudKit: FriendDoorCloud {
    private let container: CKContainer
    private let zoneID: CKRecordZone.ID
    private let account: String
    private let sink: FriendChapterCloudSink

    init(container: CKContainer, zone: FriendChapterZone, account: String) {
        self.container = container
        // As `FriendChapterCloud` spells it, whose records go with the share.
        zoneID = CKRecordZone.ID(zoneName: zone.zoneName, ownerName: zone.zoneOwnerName)
        self.account = account
        sink = FriendChapterCloudSink(container: container, zone: zone, account: account, pictureFile: { _ in nil })
    }

    var canTakeRequests: Bool {
        if #available(macOS 26.0, iOS 26.0, *) { return FriendChapterFlag.isEnabled }
        return false
    }

    func people() async throws -> FriendPeople<CKShare> {
        guard FriendChapterFlag.isEnabled, #available(macOS 26.0, iOS 26.0, *) else { throw FriendSendTrouble.other("system") }
        do {
            let id = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
            guard let share = try await container.privateCloudDatabase.record(for: id) as? CKShare,
                  let version = share.recordChangeTag else { throw FriendSendTrouble.gone }
            return FriendPeople(
                share: share, version: version,
                askers: share.requesters.enumerated().map { (index: Int, person: CKShare.AccessRequester) -> FriendAsker in
                    let info = person.participantLookupInfo
                    return FriendAsker(
                        id: index, account: Self.accountName(person.userIdentity, me: account), name: Self.name(person.userIdentity),
                        contact: info.emailAddress ?? info.phoneNumber
                    )
                },
                members: Self.guests(in: share).enumerated().map { (index: Int, person: CKShare.Participant) -> FriendMember in
                    FriendMember(
                        id: index, account: Self.accountName(person.userIdentity, me: account), name: Self.name(person.userIdentity),
                        // Unknown isn't out: nobody loses photos for it.
                        isIn: ![.pending, .removed].contains(person.acceptanceStatus)
                    )
                }
            )
        } catch {
            throw error as? FriendSendTrouble ?? FriendChapterCloudSink.trouble(of: error)
        }
    }

    private static func guests(in share: CKShare) -> [CKShare.Participant] { share.participants.filter { $0.role != .owner } }

    /// iCloud may write the account that is signed in by a placeholder.
    private static func accountName(_ identity: CKUserIdentity, me account: String) -> String? {
        guard let name = identity.userRecordID?.recordName, !name.isEmpty else { return nil }
        return name == CKCurrentUserDefaultName ? account : name
    }

    private static func name(_ identity: CKUserIdentity) -> String? {
        let name = identity.nameComponents.map { PersonNameComponentsFormatter.localizedString(from: $0, style: .default) }
        return name?.isEmpty == false ? name : nil
    }

    func approval(of asker: FriendAsker, in share: CKShare, saving writer: FriendSave?) async throws -> [CKRecord] {
        guard FriendChapterFlag.isEnabled, #available(macOS 26.0, iOS 26.0, *) else { throw FriendSendTrouble.other("system") }
        let records = try FriendChapterCloudSink.records(
            [writer].compactMap { $0 }, in: share.recordID.zoneID, account: account, pictureFile: { _ in nil }
        )
        let person = try await participant(for: Self.requester(asker, in: share, me: account).participantLookupInfo)
        // Of two spellings of one zone CloudKit might make two requests, and
        // then the person could get in without the record.
        guard records.allSatisfy({ $0.recordID.zoneID == share.recordID.zoneID }) else { throw FriendSendTrouble.other("zone spelling") }
        // Whoever was found by an address must be who asked, and the starter
        // must have been able to see whether they are known here.
        if let found = Self.accountName(person.userIdentity, me: account), found != asker.account {
            throw FriendSendTrouble.other("another person")
        }
        person.permission = .readWrite
        share.addParticipant(person)
        return [share] + records
    }

    func refusal(of asker: FriendAsker, in share: CKShare) throws -> [CKRecord] {
        guard FriendChapterFlag.isEnabled, #available(macOS 26.0, iOS 26.0, *) else { throw FriendSendTrouble.other("system") }
        share.denyRequesters([try Self.requester(asker, in: share, me: account)])
        return [share]
    }

    func removal(of member: FriendMember, in share: CKShare, saving writer: FriendSave?) throws -> [CKRecord] {
        let records = try FriendChapterCloudSink.records(
            [writer].compactMap { $0 }, in: share.recordID.zoneID, account: account, pictureFile: { _ in nil }
        )
        guard records.allSatisfy({ $0.recordID.zoneID == share.recordID.zoneID }) else { throw FriendSendTrouble.other("zone spelling") }
        share.removeParticipant(try Self.guest(member, in: share, me: account))
        return [share] + records
    }

    /// The share is the very one the member was read from.
    static func guest(_ member: FriendMember, in share: CKShare, me account: String) throws -> CKShare.Participant {
        let guests = guests(in: share)
        guard guests.indices.contains(member.id),
              accountName(guests[member.id].userIdentity, me: account) == member.account else {
            throw FriendSendTrouble.other("no such member")
        }
        return guests[member.id]
    }

    func request(_ saves: [FriendSave]) throws -> [CKRecord] { try sink.request(saves, deleting: []).saves }

    func send(_ request: [CKRecord]) async -> FriendAnswer { await sink.send(.init(saves: request)) }

    /// The share is the very one the asker was read from.
    @available(macOS 26.0, iOS 26.0, *)
    static func requester(_ asker: FriendAsker, in share: CKShare, me account: String) throws -> CKShare.AccessRequester {
        guard share.requesters.indices.contains(asker.id) else { throw FriendSendTrouble.other("no such request") }
        let person = share.requesters[asker.id]
        guard accountName(person.userIdentity, me: account) == asker.account else { throw FriendSendTrouble.other("no such request") }
        return person
    }

    private func participant(for info: CKUserIdentity.LookupInfo) async throws -> CKShare.Participant {
        guard info.emailAddress != nil || info.phoneNumber != nil || info.userRecordID != nil else {
            throw FriendSendTrouble.other("no way to look them up")
        }
        let found = OSAllocatedUnfairLock<Result<CKShare.Participant, any Error>?>(uncheckedState: nil)
        let operation = CKFetchShareParticipantsOperation(userIdentityLookupInfos: [info])
        operation.qualityOfService = .userInitiated
        operation.perShareParticipantResultBlock = { (_: CKUserIdentity.LookupInfo, result: Result<CKShare.Participant, any Error>) in
            found.withLockUnchecked { $0 = result }
        }
        let container = container
        do {
            return try await withCheckedThrowingContinuation { (done: CheckedContinuation<CKShare.Participant, any Error>) in
                operation.fetchShareParticipantsResultBlock = { (whole: Result<Void, any Error>) in
                    switch (found.withLockUnchecked { $0 }, whole) {
                    case (.success(let person)?, _): done.resume(returning: person)
                    case (.failure(let error)?, _), (nil, .failure(let error)): done.resume(throwing: error)
                    case (nil, .success): done.resume(throwing: FriendSendTrouble.other("not found"))
                    }
                }
                container.add(operation)
            }
        } catch {
            throw error as? FriendSendTrouble ?? FriendChapterCloudSink.trouble(of: error)
        }
    }
}
