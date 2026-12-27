// high-risk: sharing: the sharing lab's own look at chapter zones and at what is left on disk
#if DEBUG
import CloudKit
import CryptoKit
import Foundation
import MomentsCore

/// The sharing lab's look at chapters shared with friends that does not go
/// through the app's own sharing code: iCloud read record by record, and the
/// disk searched by content. So a check that nothing is left with a removed
/// friend does not rest on the code it checks. Only through the lab's
/// mailbox, in CloudKit's development environment, on made-up photos.
@MainActor
struct SharingLabChapterProbe {
    static let zonePrefix = SharingController.labChapterZonePrefix
    static let operations: Set<String> = ["chapterZones", "chapterTamper", "chapterLeftovers", "chapterPlant"]

    /// The app's own iCloud container; nil while signed out.
    let cloud: () -> CKContainer?
    /// Where the app keeps things: its library folder (backups, previews and
    /// sync state included), its caches and its temporary folder.
    let appFolders: [URL]
    /// Where CloudKit itself keeps what it downloaded.
    let systemFolders: [URL]

    /// The folders of the app that runs, with its library in `library`.
    static func liveFolders(library: URL) -> (app: [URL], system: [URL]) {
        let caches = URL.cachesDirectory
        let own = Bundle.main.bundleIdentifier.map { [caches.appending(path: $0, directoryHint: .isDirectory)] } ?? []
        return ([library, FileManager.default.temporaryDirectory] + own,
                [caches.appending(path: "CloudKit", directoryHint: .isDirectory)])
    }

    func perform(_ command: SharingLabCommand) async throws -> [String: SharingLabValue] {
        switch command.op {
        case "chapterZones":
            return ["zones": .array(try await zones())]
        case "chapterTamper":
            try await tamper(command)
            return [:]
        case "chapterLeftovers":
            let decoder = JSONDecoder()
            let texts = try decoder.decode([String].self, from: Data(command.argument("texts").utf8))
            let hashes = try decoder.decode([String].self, from: Data(command.argument("hashes").utf8))
            let app = appFolders, system = systemFolders
            return try await Task.detached { () throws -> [String: SharingLabValue] in
                try Self.leftovers(texts: texts, hashes: Set(hashes), app: app, system: system).values
            }.value
        case "chapterPlant":
            try await plant(command)
            return [:]
        default:
            throw SharingLabError.unknownOperation(command.op)
        }
    }

    // MARK: iCloud

    private func requireCloud() throws -> CKContainer {
        guard let cloud = cloud() else { throw SharingLabError.refused("iCloud is not ready") }
        return cloud
    }

    /// Every chapter zone this account can open, own and joined.
    private func zones() async throws -> [SharingLabValue] {
        let cloud = try requireCloud()
        var out: [SharingLabValue] = []
        for (database, mine) in [(cloud.privateCloudDatabase, true), (cloud.sharedCloudDatabase, false)] {
            for zone in try await database.allRecordZones() where zone.zoneID.zoneName.hasPrefix(Self.zonePrefix) {
                do {
                    let records = try await Self.records(in: zone.zoneID, of: database)
                    out.append(Self.describe(zone.zoneID, mine: mine, records: records))
                } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
                    // Ended between the list and the read.
                }
            }
        }
        return out
    }

    private static func records(in zoneID: CKRecordZone.ID, of database: CKDatabase) async throws -> [CKRecord] {
        var records: [CKRecord.ID: CKRecord] = [:]
        var token: CKServerChangeToken?
        while true {
            let page = try await database.recordZoneChanges(inZoneWith: zoneID, since: token)
            for (id, result) in page.modificationResultsByID { records[id] = try result.get().record }
            for deletion in page.deletions { records[deletion.recordID] = nil }
            token = page.changeToken
            if !page.moreComing { return Array(records.values) }
        }
    }

    /// What the script checks: field names, all texts (made up by the lab),
    /// a picture's hash. Never an account, a coordinate or a person's name.
    static func describe(_ zoneID: CKRecordZone.ID, mine: Bool, records: [CKRecord]) -> SharingLabValue {
        let share = records.compactMap { $0 as? CKShare }.first
        let others = share?.participants.filter { $0.role != .owner && $0.acceptanceStatus != .removed }.count ?? 0
        let values = records.filter { !($0 is CKShare) }
            .sorted { $0.recordID.recordName < $1.recordID.recordName }
            .map(Self.describe(record:))
        return .object([
            "chapter": .string(String(zoneID.zoneName.dropFirst(zonePrefix.count))),
            "mine": .bool(mine),
            "others": .int(others),
            "publicPermission": .string(share.map { $0.publicPermission == .none ? "none" : "open" } ?? "no share"),
            "records": .array(values),
        ])
    }

    static func describe(record: CKRecord) -> SharingLabValue {
        let fields = Set(record.allKeys()).union(record.encryptedValues.allKeys()).sorted()
        let strings = fields.compactMap { (field: String) -> String? in
            (record[field] as? String) ?? (record.encryptedValues[field] as? String)
        }
        let picture = fields.lazy.compactMap { (field: String) -> Data? in
            (record[field] as? CKAsset)?.fileURL.flatMap { try? Data(contentsOf: $0) }
                ?? (record[field] as? Data) ?? (record.encryptedValues[field] as? Data)
        }.first
        let emptied = record["deletedAt"] != nil || record.encryptedValues["deletedAt"] != nil
        return .object([
            "type": .string(record.recordType),
            "name": .string(record.recordID.recordName),
            "fields": .array(fields.map { .string($0) }),
            "strings": .array(strings.map { .string($0) }),
            "hash": .optional(picture.map(hash)),
            "takenOut": .bool(emptied),
        ])
    }

    /// The zone and record a command names, only in a chapter shared by
    /// somebody else: the owner's own data is never changed this way.
    private func joined(_ command: SharingLabCommand) async throws -> (database: CKDatabase, record: CKRecord) {
        let database = try requireCloud().sharedCloudDatabase
        let zoneName = Self.zonePrefix + (try command.argument("chapter"))
        guard let zone = try await database.allRecordZones().first(where: { $0.zoneID.zoneName == zoneName }) else {
            throw SharingLabError.notFound("a chapter somebody shared")
        }
        let id = CKRecord.ID(recordName: try command.argument("record"), zoneID: zone.zoneID)
        return (database, try await database.record(for: id))
    }

    /// A friend changes or deletes a record of the owner's, which iCloud
    /// lets everybody in the zone do, whatever the app allows.
    private func tamper(_ command: SharingLabCommand) async throws {
        let (database, record) = try await joined(command)
        if command.args["delete"] == "true" {
            _ = try await database.deleteRecord(withID: record.recordID)
            return
        }
        let text = try command.argument("text")
        if record["text"] != nil {
            record["text"] = text
        } else {
            record.encryptedValues["text"] = text
        }
        _ = try await database.save(record)
    }

    // MARK: The disk

    struct Leftovers: Equatable {
        /// Files that are one of the pictures, byte for byte.
        var pictures = 0
        /// Files with one of the texts in them, databases left out.
        var texts = 0
        /// Database files with a text in their raw bytes: a row, or a page
        /// SQLite has freed and not written over yet.
        var databaseTraces = 0
        /// Files of CloudKit's own cache with one of the pictures.
        var systemCopies = 0
        /// Files that could not be read: the search proves nothing about them.
        var unread = 0
        /// The kinds of file found, never their paths (they may name an account).
        var kinds: Set<String> = []

        var values: [String: SharingLabValue] {
            ["pictures": .int(pictures), "texts": .int(texts), "databaseTraces": .int(databaseTraces),
             "systemCopies": .int(systemCopies), "unread": .int(unread), "kinds": .array(kinds.sorted().map { .string($0) })]
        }
    }

    nonisolated static func leftovers(texts: [String], hashes: Set<String>, app: [URL], system: [URL]) throws -> Leftovers {
        var found = Leftovers()
        let needles = texts.map { Data($0.utf8) }
        for file in try files(in: app) {
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
                // A file the app removed meanwhile is gone, not unread.
                if FileManager.default.fileExists(atPath: file.path) { found.unread += 1 }
                continue
            }
            let kind = file.pathExtension.isEmpty ? "no extension" : file.pathExtension
            if hashes.contains(hash(data)) {
                found.pictures += 1
                found.kinds.insert(kind)
            }
            guard needles.contains(where: { data.range(of: $0) != nil }) else { continue }
            if isDatabase(file, data) {
                found.databaseTraces += 1
            } else {
                found.texts += 1
                found.kinds.insert(kind)
            }
        }
        for file in try files(in: system) {
            if let data = try? Data(contentsOf: file, options: .mappedIfSafe), hashes.contains(hash(data)) { found.systemCopies += 1 }
        }
        return found
    }

    nonisolated private static func isDatabase(_ file: URL, _ data: Data) -> Bool {
        data.starts(with: Data("SQLite format 3".utf8)) || file.path.hasSuffix("-wal") || file.path.hasSuffix("-shm")
    }

    /// Every regular file below `folders`, hidden ones too. A folder that is
    /// not there has none; one that cannot be read fails the search.
    nonisolated private static func files(in folders: [URL]) throws -> [URL] {
        var out: [URL] = []
        for folder in folders where FileManager.default.fileExists(atPath: folder.path) {
            var failure: (any Error)?
            let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) { (url: URL, error: any Error) -> Bool in
                if FileManager.default.fileExists(atPath: url.path) { failure = error }
                return true
            }
            while let file = walk?.nextObject() as? URL {
                if (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true { out.append(file) }
            }
            if let failure { throw failure }
        }
        return out
    }

    nonisolated static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Leaves one picture or text where the app keeps things, so the script
    /// sees its own check go red; `remove` takes it away again.
    private func plant(_ command: SharingLabCommand) async throws {
        guard let folder = appFolders.first else { throw SharingLabError.refused("this Mac has no library folder") }
        let file = folder.appending(path: "lab-planted-leftover")
        switch try command.argument("kind") {
        case "picture":
            let record = try await joined(command).record
            guard let source = (record["preview"] as? CKAsset)?.fileURL else { throw SharingLabError.notFound("a picture on that record") }
            try Data(contentsOf: source).write(to: file)
        case "text":
            try Data(command.argument("text").utf8).write(to: file)
        case "remove":
            try FileManager.default.removeItem(at: file)
        case let other:
            throw SharingLabError.refused("kind is picture, text or remove, not \(other)")
        }
    }
}
#endif
