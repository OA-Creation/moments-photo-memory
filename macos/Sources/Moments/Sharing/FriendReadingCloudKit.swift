// high-risk: sharing: reads one chapter with friends for its page, and keeps its pictures on this device
import CloudKit
import CryptoKit
import Foundation
import MomentsCore

/// The pictures of the chapters that were opened, on this device only: a
/// folder for each account and in it one for each chapter. The system may
/// empty it at any time; then they are loaded again.
struct FriendPictureFiles: Sendable {
    private let account: URL

    /// - Parameter caches: the app's own caches folder.
    init(caches: URL, account: String) {
        self.account = SyncStateStore.accountFolder(root: Self.root(caches), accountID: account)
    }

    static func root(_ caches: URL) -> URL { caches.appending(path: "Friend Pictures", directoryHint: .isDirectory) }

    func pictures(of zone: FriendChapterZone) -> FriendCoverFiles {
        let name = SHA256.hash(data: Data("\(zone.zoneOwnerName)|\(zone.zoneName)".utf8)).map { String(format: "%02x", $0) }.joined()
        return FriendCoverFiles(folder: account.appending(path: name, directoryHint: .isDirectory))
    }

    /// Nothing of another account stays.
    func removeOtherAccounts() { Self.remove(besides: [account.lastPathComponent], in: account.deletingLastPathComponent()) }

    /// Nothing of a chapter stays that is surely not in the list any more.
    func keepOnly(_ zones: [FriendChapterZone]) {
        Self.remove(besides: Set(zones.map { pictures(of: $0).folder.lastPathComponent }), in: account)
    }

    private static func remove(besides kept: Set<String>, in folder: URL) {
        let files = FileManager.default
        for item in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        where !kept.contains(item.lastPathComponent) { try? files.removeItem(at: item) }
    }
}

extension FriendShelfCloudKit {
    /// What iCloud calls whoever is in, by account. Empty if it can't be
    /// had. Only to show, never kept.
    func names(in zone: FriendChapterZone) async -> [String: String] {
        guard let share = await record(of: zone) else { return [:] }
        var names: [String: String] = [:]
        for person in share.participants {
            guard let account = person.userIdentity.userRecordID?.recordName, account != CKCurrentUserDefaultName,
                  let name = FriendDoorCloudKit.name(person.userIdentity) else { continue }
            names[account] = name
        }
        return names
    }

    /// Who is in, as every guest may see it. Nil if it can't be had.
    private func list(of zone: FriendChapterZone, me account: String) async -> FriendList? {
        guard let share = await record(of: zone) else { return nil }
        return FriendList(starter: FriendDoorCloudKit.name(share.owner.userIdentity), members: FriendDoorCloudKit.members(of: share, me: account))
    }

    private func record(of zone: FriendChapterZone) async -> CKShare? {
        let id = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone.cloudID)
        return try? await database(of: zone).record(for: id) as? CKShare
    }

    /// One page's way to its chapter, with a reader of its own.
    func readingTools(
        for zone: FriendChapterZone, account: String, files: FriendPictureFiles, sender: (any FriendContributing)?,
        people: FriendPeopleModel?, stay: FriendStayModel?, stop: FriendStopModel?
    ) -> FriendReadingTools {
        let reader = FriendChapterReader(zone: zone, account: account, source: source(of: zone))
        let pictures: FriendCoverFiles = files.pictures(of: zone)
        return FriendReadingTools(
            read: { () async throws -> FriendChapterReading in
                let chapter = try await reader.read()
                stay?.saw(chapter)
                return chapter.reading
            },
            names: { () async -> [String: String] in await self.names(in: zone) },
            picture: { (photo: FriendPhotoID) async -> URL? in
                await pictures.picture(photo, of: zone, from: self, isWanted: { reader.isOpen })
            },
            keepOnly: { (photos: Set<FriendPhotoID>) in pictures.keepPhotos(photos) },
            close: { reader.close() },
            sender: sender,
            people: people,
            stay: stay,
            stop: stop,
            list: { () async -> FriendList? in await self.list(of: zone, me: account) }
        )
    }
}
