// high-risk: sharing: the sharing lab's own look at chapter zones and at what is left on disk
#if DEBUG
import CloudKit
import CryptoKit
import Foundation
import ImageIO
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
    /// The library folder, which must be there.
    let library: URL
    /// Wherever else the app keeps things; one that is not there is empty.
    let appFolders: [URL]
    /// Where CloudKit itself keeps what it downloaded.
    let systemFolders: [URL]

    /// The probe on the app that runs. A new place where the app keeps
    /// photos or words belongs in this list.
    static func live(library: LibraryLocation, cloud: @escaping () -> CKContainer?) -> SharingLabChapterProbe {
        let caches = URL.cachesDirectory
        let bundle = Bundle.main.bundleIdentifier ?? "Moments"
        let named = ["ChapterFilms", "BoundPersonPrototypes", "Moments", bundle].map { caches.appending(path: $0) }
        let preferences = URL.libraryDirectory.appending(path: "Preferences/\(bundle).plist")
        let others = [library.filmsFolderURL, WidgetSnapshotWriter.shared.containerURL].compactMap { $0 }
        let friends: [URL] = [
            FriendCoverFiles.root(caches), FriendPictureFiles.root(caches), MyWriting.root(besideLibrary: library.folder),
            FriendJournal.root(besideLibrary: library.folder), FriendRequestNotes.root(besideLibrary: library.folder)
        ]
        return SharingLabChapterProbe(
            cloud: cloud, library: library.folder,
            appFolders: [MomentsPersistence.appDataFolder, FileManager.default.temporaryDirectory, preferences] + named + others + friends,
            systemFolders: [caches.appending(path: "CloudKit")]
        )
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
            let pictures = try decoder.decode([Picture].self, from: Data(command.argument("pictures").utf8))
            let (library, app, system) = (self.library, self.appFolders, self.systemFolders)
            return try await Task.detached { () throws -> [String: SharingLabValue] in
                try Self.leftovers(texts: texts, pictures: pictures, library: library, app: app, system: system).values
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

    /// The only fields whose texts are told; other fields only by name, for
    /// they may hold an account or a person's name.
    private static let toldFields: Set<String> = ["name", "text", "mediaID"]

    /// What the script checks. Never an account, a coordinate or a person.
    static func describe(_ zoneID: CKRecordZone.ID, mine: Bool, records: [CKRecord]) -> SharingLabValue {
        let share = records.compactMap { $0 as? CKShare }.first
        let others = share?.participants.filter { $0.role != .owner && $0.acceptanceStatus != .removed }.count ?? 0
        let values = records.filter { !($0 is CKShare) }
            .sorted { $0.recordID.recordName < $1.recordID.recordName }
            .map(Self.describe(record:))
        return .object([
            "chapter": .string(zoneID.zoneName),
            "mine": .bool(mine),
            "others": .int(others),
            "publicPermission": .string(share.map { $0.publicPermission == .none ? "none" : "open" } ?? "no share"),
            "records": .array(values),
        ])
    }

    static func describe(record: CKRecord) -> SharingLabValue {
        let fields = Set(record.allKeys()).union(record.encryptedValues.allKeys()).sorted()
        let strings = fields.filter(toldFields.contains).compactMap { (field: String) -> String? in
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
            "picture": .optional(picture.flatMap { Picture($0) }?.encoded),
            "takenOut": .bool(emptied),
        ])
    }

    /// The zone and record a command names, only in a chapter shared by
    /// somebody else: the owner's own data is never changed this way.
    private func joined(_ command: SharingLabCommand) async throws -> (database: CKDatabase, record: CKRecord) {
        let database = try requireCloud().sharedCloudDatabase
        let zoneName = try command.argument("chapter")
        guard zoneName.hasPrefix(Self.zonePrefix), let zone = try await database.allRecordZones().first(where: { $0.zoneID.zoneName == zoneName }) else {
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

    /// What to know a picture by: as a file of its own, inside another file
    /// (a database's row), and scaled or encoded again (a thumbnail).
    struct Picture: Codable, Equatable, Sendable {
        var hash: String
        /// Three short pieces of its bytes; a database may split a long one.
        var pieces: [Data]
        /// Its colours on a grid of 4 by 4. The lab's photos are gradients of
        /// clearly different colours, so this tells them apart.
        var look: [UInt8]

        init?(_ data: Data) {
            guard let look = Self.look(data), data.count > 400 else { return nil }
            hash = SharingLabChapterProbe.hash(data)
            pieces = [2, 3, 4].map { (part: Int) -> Data in
                let start = data.startIndex + data.count * part / 5
                return data.subdata(in: start..<(start + 48))
            }
            self.look = look
        }

        var encoded: String? { (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } }

        var isUsable: Bool { hash.count == 64 && pieces.count == 3 && pieces.allSatisfy { $0.count == 48 } && look.count == 48 }

        func resembles(_ other: [UInt8]) -> Bool {
            look.count == other.count && zip(look, other).allSatisfy { abs(Int($0) - Int($1)) <= 20 }
        }

        static func look(_ data: Data) -> [UInt8]? {
            // design-allow: image-decode small made-up pictures, in a debug lab, off the main thread when searching
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            var pixels = [UInt8](repeating: 0, count: 64)
            let drawn = pixels.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Bool in
                guard let context = CGContext(
                    data: buffer.baseAddress, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                    space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                ) else { return false }
                context.interpolationQuality = .high
                context.draw(image, in: CGRect(x: 0, y: 0, width: 4, height: 4))
                return true
            }
            return drawn ? pixels.enumerated().filter { $0.offset % 4 != 3 }.map(\.element) : nil
        }
    }

    struct Leftovers: Equatable {
        /// Files that are, hold or show one of the pictures, databases left out.
        var pictures = 0
        /// Files with one of the texts in them, databases left out.
        var texts = 0
        /// Database files with a text or a piece of a picture in their raw
        /// bytes: a row, or a page SQLite has freed and not written over yet.
        var databaseTraces = 0
        /// Files of CloudKit's own cache with one of the pictures.
        var systemCopies = 0
        /// What could not be read: the search proves nothing about it.
        var unread = 0
        var systemUnread = 0
        /// The kinds of file found, never their paths (they may name an account).
        var kinds: Set<String> = []

        var values: [String: SharingLabValue] {
            ["pictures": .int(pictures), "texts": .int(texts), "databaseTraces": .int(databaseTraces),
             "systemCopies": .int(systemCopies), "unread": .int(unread), "systemUnread": .int(systemUnread),
             "kinds": .array(kinds.sorted().map { .string($0) })]
        }
    }

    nonisolated static func leftovers(
        texts: [String], pictures: [Picture], library: URL, app: [URL], system: [URL]
    ) throws -> Leftovers {
        // A search for nothing, or for words a file may hold in another
        // spelling (escaped, UTF-16), would find nothing and look like success.
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 -.")
        guard !(texts.isEmpty && pictures.isEmpty), pictures.allSatisfy(\.isUsable),
              texts.allSatisfy({ $0.count >= 8 && $0.unicodeScalars.allSatisfy(plain.contains) }) else {
            throw SharingLabError.refused("nothing to search for, or not in plain letters")
        }
        guard FileManager.default.fileExists(atPath: library.path) else { throw SharingLabError.refused("no library folder") }
        var found = Leftovers()
        let words = texts.map { Data($0.utf8) }, pieces = pictures.flatMap(\.pieces)
        for file in files(in: [library] + app, unread: &found.unread) {
            guard let data = read(file, unread: &found.unread) else { continue }
            let hasWords = words.contains { data.range(of: $0) != nil }
            let hasPicture = shows(pictures, pieces, data)
            guard hasWords || hasPicture else { continue }
            if data.starts(with: Data("SQLite format 3".utf8)) || file.path.hasSuffix("-wal") || file.path.hasSuffix("-shm") {
                found.databaseTraces += 1
                continue
            }
            if hasPicture { found.pictures += 1 }
            if hasWords { found.texts += 1 }
            found.kinds.insert(file.pathExtension.isEmpty ? "no extension" : file.pathExtension)
        }
        for file in files(in: system, unread: &found.systemUnread) {
            if let data = read(file, unread: &found.systemUnread), shows(pictures, pieces, data) { found.systemCopies += 1 }
        }
        return found
    }

    nonisolated private static func shows(_ pictures: [Picture], _ pieces: [Data], _ data: Data) -> Bool {
        guard !pictures.isEmpty else { return false }
        let digest = Self.hash(data)
        if pictures.contains(where: { $0.hash == digest }) { return true }
        // Two different gradients may share a run of bytes, so a file that is
        // a picture is told by its colours, and only others by the pieces.
        if let look = Picture.look(data) {
            return pictures.contains { $0.resembles(look) }
        }
        return pieces.contains { data.range(of: $0) != nil }
    }

    /// A file the app removed meanwhile is gone, not unread.
    nonisolated private static func read(_ file: URL, unread: inout Int) -> Data? {
        if let data = try? Data(contentsOf: file, options: .mappedIfSafe) { return data }
        if FileManager.default.fileExists(atPath: file.path) { unread += 1 }
        return nil
    }

    /// Every file at or below `places`, hidden ones too, each once.
    nonisolated private static func files(in places: [URL], unread: inout Int) -> [URL] {
        let fm = FileManager.default
        var out: [String: URL] = [:]
        var missed = 0
        let shared = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        for place in places.map({ $0.resolvingSymlinksInPath() }) where fm.fileExists(atPath: place.path) {
            var below: [URL] = [place]
            while let next = below.popLast() {
                // Many programs share the temporary folder; Apple's own are left out there.
                if place.path == shared, next != place, next.lastPathComponent.hasPrefix("com.apple.") { continue }
                do {
                    let kind = try next.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                    if kind.isDirectory == true {
                        below += try fm.contentsOfDirectory(at: next, includingPropertiesForKeys: nil)
                    } else if kind.isRegularFile == true {
                        out[next.path] = next
                    }
                } catch {
                    if fm.fileExists(atPath: next.path) { missed += 1 }
                }
            }
        }
        unread += missed
        return Array(out.values)
    }

    nonisolated static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Leaves one picture or text where the app keeps things, so the script
    /// sees its own check go red; `remove` takes it away again.
    private func plant(_ command: SharingLabCommand) async throws {
        let file = library.appending(path: "lab-planted-leftover")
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
