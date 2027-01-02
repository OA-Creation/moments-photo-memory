// high-risk: sharing: lists the chapters shared with friends from iCloud
import CloudKit
import CryptoKit
import Foundation
import MomentsCore

/// The iCloud side of `FriendShelf`. Only reads.
struct FriendShelfCloudKit: FriendShelfCloud {
    let container: CKContainer

    func account() async throws -> String {
        do { return try await container.userRecordID().recordName } catch { throw FriendChapterCloudSink.trouble(of: error) }
    }

    func zones(account: String) async throws -> [FriendChapterZone] {
        do {
            let own = try await container.privateCloudDatabase.allRecordZones()
            let shared = try await container.sharedCloudDatabase.allRecordZones()
            return own.compactMap { FriendChapterZone(zoneName: $0.zoneID.zoneName, zoneOwnerName: account, database: .privateDatabase) }
                + shared.compactMap {
                    FriendChapterZone(zoneName: $0.zoneID.zoneName, zoneOwnerName: $0.zoneID.ownerName, database: .sharedDatabase)
                }
        } catch { throw FriendChapterCloudSink.trouble(of: error) }
    }

    func share(of zone: FriendChapterZone) async throws -> FriendShelfShare {
        let id = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone.cloudID)
        let record: CKRecord
        do { record = try await database(of: zone).record(for: id) } catch { throw FriendChapterCloudSink.trouble(of: error) }
        guard let share = record as? CKShare else { throw FriendSendTrouble.gone }
        let me = share.currentUserParticipant?.participantID
        var asks = false
        if FriendChapterFlag.isEnabled, #available(macOS 26.0, iOS 26.0, *) { asks = !share.requesters.isEmpty }
        return FriendShelfShare(
            link: share.url.flatMap { FriendChapterLink(pasted: $0.absoluteString) },
            starter: FriendDoorCloudKit.name(share.owner.userIdentity),
            others: share.participants
                .filter { $0.role != .owner && $0.participantID != me && ![.pending, .removed].contains($0.acceptanceStatus) }
                .map { FriendDoorCloudKit.name($0.userIdentity) },
            someoneAsks: asks
        )
    }

    /// The list reads no pictures of a whole chapter, so none is ever kept.
    func source(of zone: FriendChapterZone) -> FriendChapterCloud {
        FriendChapterCloud(container: container, zone: zone, keepPicture: { (_: URL) throws -> SyncAssetRef in throw CocoaError(.fileWriteUnknown) })
    }

    func database(of zone: FriendChapterZone) -> CKDatabase {
        zone.database == .privateDatabase ? container.privateCloudDatabase : container.sharedCloudDatabase
    }
}

/// The covers of the list, on this device only. The system may empty the
/// folder at any time; then they are loaded again.
struct FriendCoverFiles: Sendable {
    let folder: URL

    init(folder: URL) { self.folder = folder }

    /// - Parameter caches: the app's own caches folder.
    init(caches: URL, account: String) {
        self.init(folder: SyncStateStore.accountFolder(root: Self.root(caches), accountID: account))
    }

    static func root(_ caches: URL) -> URL { caches.appending(path: "Friend Covers", directoryHint: .isDirectory) }

    /// Nothing of another account stays, and nothing of a chapter that is
    /// surely not in the list any more.
    func keepOnly(_ covers: Set<FriendPhotoID>?) {
        let files = FileManager.default
        let root = folder.deletingLastPathComponent()
        for other in (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where other.lastPathComponent != folder.lastPathComponent { try? files.removeItem(at: other) }
        if let covers { keepPhotos(covers) }
    }

    func keepPhotos(_ photos: Set<FriendPhotoID>) {
        let files = FileManager.default
        let names = Set(photos.map { file(for: $0).lastPathComponent })
        for old in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        where !names.contains(old.lastPathComponent) { try? files.removeItem(at: old) }
    }

    /// A photo's name tells when it was taken, so the file has another one.
    func file(for photo: FriendPhotoID) -> URL {
        let name = SHA256.hash(data: Data(photo.name.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appending(path: name + ".jpg", directoryHint: .notDirectory)
    }

    /// Nil if it can't be had now.
    /// - Parameter isWanted: false once the page that asked is gone, or
    ///   somebody else is signed in: then nothing is kept.
    func picture(
        _ photo: FriendPhotoID, of zone: FriendChapterZone, from cloud: FriendShelfCloudKit, isWanted: @MainActor @Sendable () -> Bool
    ) async -> URL? {
        let target = file(for: photo)
        if FileManager.default.fileExists(atPath: target.path) { return target }
        let id = CKRecord.ID(recordName: photo.name, zoneID: zone.cloudID)
        let found = try? await cloud.database(of: zone).records(for: [id], desiredKeys: ["preview"])
        guard !Task.isCancelled, await isWanted(), case .success(let record)? = found?[id],
              let source = (record["preview"] as? CKAsset)?.fileURL else { return nil }
        return await save(source, as: photo, isWanted: isWanted)
    }

    func save(_ source: URL, as photo: FriendPhotoID, isWanted: @MainActor @Sendable () -> Bool) async -> URL? {
        let target = file(for: photo)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Not in `folder`: `keepPhotos` may clear up there meanwhile.
            let copy = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .notDirectory)
            defer { try? FileManager.default.removeItem(at: copy) }
            try FileManager.default.copyItem(at: source, to: copy)
            // The account may have changed, or the page gone, during the copy.
            guard await isWanted() else { return nil }
            try FileManager.default.moveItem(at: copy, to: target)
        } catch { return FileManager.default.fileExists(atPath: target.path) ? target : nil }
        return target
    }
}
