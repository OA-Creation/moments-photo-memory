// high-risk: sharing: makes and deletes the iCloud zone of a chapter shared with friends
import CloudKit
import Foundation
import MomentsCore

/// The iCloud side of `FriendChapterMaker`, on the Mac only. Not used yet.
struct FriendChapterCloudHost: FriendChapterHost {
    private let database: CKDatabase
    private let zoneID: CKRecordZone.ID
    private let account: String
    private let sink: FriendChapterCloudSink

    init(container: CKContainer, zone: FriendChapterZone, account: String) {
        database = container.privateCloudDatabase
        // The starter's own zone, whoever is signed in: with an account's
        // name in it, CloudKit could take it for somebody else's.
        zoneID = CKRecordZone.ID(zoneName: zone.zoneName, ownerName: CKCurrentUserDefaultName)
        self.account = account
        sink = FriendChapterCloudSink(container: container, zone: zone, account: account, pictureFile: { _ in nil })
    }

    /// Without the entitlement value `InProcessShareAccessRequests` CloudKit
    /// ends the app here, so nothing about requests is reachable while the
    /// switch is off. `tests/test_friend_chapter_flag.py` keeps the two together.
    var canTakeRequests: Bool {
        if #available(macOS 26.0, iOS 26.0, *) { return FriendChapterFlag.isEnabled }
        return false
    }

    func createZone() async throws {
        do {
            let answer = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
            guard let result = answer.saveResults[zoneID] ?? answer.saveResults.values.first else {
                throw FriendSendTrouble.other("no answer for the zone")
            }
            _ = try result.get()
        } catch {
            throw Self.trouble(of: error)
        }
    }

    func createShare(with saves: [FriendSave]) async throws {
        let records = try FriendChapterCloudSink.records(saves, in: zoneID, account: account, pictureFile: { _ in nil })
        try await send([Self.newShare(in: zoneID)] + records)
    }

    nonisolated static func newShare(in zoneID: CKRecordZone.ID) -> CKShare {
        let share = CKShare(recordZoneID: zoneID)
        share.publicPermission = .none
        // iCloud shows it to people who are in; the chapter's name stays
        // inside the chapter.
        share[CKShare.SystemFieldKey.title] = "Moments"
        return share
    }

    /// Measured (12-30): the share is saved first and read again, then told
    /// to take requests.
    func allowRequests() async throws {
        guard FriendChapterFlag.isEnabled, #available(macOS 26.0, iOS 26.0, *) else { throw FriendSendTrouble.other("system") }
        let share = try await share()
        guard !share.allowsAccessRequests else { return }
        share.allowsAccessRequests = true
        try await send([share])
    }

    func isShareReady() async throws -> Bool {
        guard FriendChapterFlag.isEnabled, #available(macOS 26.0, iOS 26.0, *) else { return false }
        let share = try await share()
        return share.url != nil && share.publicPermission == .none && share.allowsAccessRequests
    }

    func deleteZone() async throws {
        do { _ = try await database.deleteRecordZone(withID: zoneID) } catch {
            guard !LiveCircleSharingCloud.isZoneOrShareGone(error) else { return }
            throw Self.trouble(of: error)
        }
    }

    private func share() async throws -> CKShare {
        do {
            let id = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
            guard let share = try await database.record(for: id) as? CKShare else { throw FriendSendTrouble.gone }
            return share
        } catch {
            throw Self.trouble(of: error)
        }
    }

    private func send(_ records: [CKRecord]) async throws {
        let answer = await sink.send(.init(saves: records))
        guard answer.saved(all: records.map(\.recordID.recordName)) else {
            throw answer.trouble ?? FriendSendTrouble.other("no answer for a record")
        }
    }

    private static func trouble(of error: any Error) -> FriendSendTrouble {
        error as? FriendSendTrouble ?? FriendChapterCloudSink.trouble(of: error)
    }
}
