// high-risk: sharing: reads a chapter shared with friends from iCloud
import CloudKit
import Foundation
import MomentsCore

/// The iCloud side of `FriendChapterReader`. Not used by either app yet.
struct FriendChapterCloud: FriendChapterSource {
    /// Keeps a downloaded picture in a folder of this account. CloudKit
    /// deletes its own file soon.
    typealias KeepPicture = @Sendable (URL) throws -> SyncAssetRef

    private let container: CKContainer
    private let database: CKDatabase
    private let zoneID: CKRecordZone.ID
    private let keepPicture: KeepPicture

    init(container: CKContainer, zone: FriendChapterZone, keepPicture: @escaping KeepPicture) {
        self.container = container
        database = zone.database == .privateDatabase ? container.privateCloudDatabase : container.sharedCloudDatabase
        zoneID = CKRecordZone.ID(zoneName: zone.zoneName, ownerName: zone.zoneOwnerName)
        self.keepPicture = keepPicture
    }

    func account() async throws -> String {
        do { return try await container.userRecordID().recordName } catch { throw Self.failure(of: error, in: zoneID) }
    }

    func page(
        after token: CKServerChangeToken?, withPictures: Bool, check: () throws -> Void
    ) async throws -> FriendReadPage<CKServerChangeToken> {
        let page: ZoneDirectRead.Page
        do {
            page = try await ZoneDirectRead.page(
                in: database, zoneID: zoneID, since: token, desiredKeys: Self.texts + (withPictures ? [Self.picture] : [])
            )
        } catch {
            throw Self.failure(of: error, in: zoneID)
        }
        try check()
        let items = await Self.items(page.modifications, missed: page.missed, keepPicture: keepPicture)
        let share = page.modifications.lazy.compactMap { $0 as? CKShare }.first
        return FriendReadPage(
            items: items, deleted: page.deletions.map(\.id.recordName),
            members: share.map { Set($0.participants.compactMap { $0.userIdentity.userRecordID?.recordName }) },
            token: page.token, moreComing: page.moreComing
        )
    }

    private nonisolated static let texts = ["name", "text", "mediaID"]
    private nonisolated static let picture = "preview"

    /// Off the main actor: it copies pictures.
    nonisolated static func items(
        _ records: [CKRecord], missed: Set<String>, keepPicture: KeepPicture
    ) async -> [FriendReadPage<CKServerChangeToken>.Item] {
        let read = records.map { record in
            var stored = FriendStoredRecord(
                type: record.recordType, name: record.recordID.recordName, creator: record.creatorUserRecordID?.recordName,
                modifier: record.lastModifiedUserRecordID?.recordName, created: record.creationDate, fields: [:]
            )
            for field in texts {
                guard let value = record[field] else { continue }
                // Something else than a text stays visible as damaged. Left
                // out, words under a photo would move into the chapter.
                stored.fields[field] = (value as? String).map(SyncValue.string) ?? .data(Data())
            }
            if let asset = record[picture] as? CKAsset {
                if let file = asset.fileURL, let kept = try? keepPicture(file) {
                    stored.fields[picture] = .asset(kept)
                } else {
                    stored.isRead = false
                }
            }
            return FriendReadPage<CKServerChangeToken>.Item(
                record: stored, systemFields: CloudKitRecordCoding.encodeSystemFields(record)
            )
        }
        return read + missed.sorted().map { name in
            .init(
                record: FriendStoredRecord(type: "", name: name, creator: nil, modifier: nil, created: nil, fields: [:], isRead: false),
                systemFields: nil
            )
        }
    }

    nonisolated static func failure(of error: any Error, in zoneID: CKRecordZone.ID) -> any Error {
        if error is CancellationError { return error }
        switch (error as? CKError)?.code {
        case .operationCancelled: return CancellationError()
        case .notAuthenticated, .accountTemporarilyUnavailable: return FriendReadFailure.wrongAccount
        default: break
        }
        return switch ZoneDirectRead.failure(of: error, in: zoneID) {
        case .zoneGone: FriendReadFailure.notThere
        case .tokenExpired: FriendReadFailure.tokenExpired
        case .wait(let seconds): FriendReadFailure.wait(seconds: seconds)
        case .other: FriendReadFailure.other(FriendErrorLog.text(for: error))
        }
    }
}
