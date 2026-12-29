// high-risk: sharing: the sharing lab's own requests around ending a made-up chapter, and many pictures in one request
#if DEBUG
import CloudKit
import CryptoKit
import Foundation
import MomentsCore

/// Two more questions of the sharing lab, on the made-up chapters of
/// `SharingLabGateProbe` and with none of the app's sharing code: what still
/// gets through while the owner ends a chapter (`friend-stop`), and whether
/// many pictures land in one request, whole or not at all (`friend-many`).
/// It only sends and reports; `scripts/sharing_lab_friend_ends.py` judges.
@MainActor
struct SharingLabStopProbe {
    static let operations: Set<String> = ["stopWhile", "stopThere", "stopHoldLink", "stopAccept", "manySave", "manyRead"]

    /// The app's own iCloud container; nil while signed out.
    let cloud: () -> CKContainer?

    /// By chapter: what a device keeps that looked at the link and has not accepted yet.
    private static var links: [String: CKShare.Metadata] = [:]

    func perform(_ command: SharingLabCommand) async throws -> [String: SharingLabValue] {
        guard let container = cloud() else { throw SharingLabError.refused("iCloud is not ready") }
        do {
            switch command.op {
            case "stopWhile": return try await stopWhile(command, in: container)
            case "stopThere":
                let chapter = try command.argument("chapter")
                let names = try await container.privateCloudDatabase.allRecordZones().map { (zone: CKRecordZone) -> String in zone.zoneID.zoneName }
                return ["there": .bool(names.contains(chapter))]
            case "stopHoldLink": return try await holdLink(command, in: container)
            case "stopAccept": return try await accept(command, in: container)
            case "manySave": return try await saveMany(command, in: container)
            case "manyRead": return try await readMany(command, in: container)
            default: throw SharingLabError.unknownOperation(command.op)
            }
        } catch let error as CKError {
            // Only the code goes out, in the form the script reads.
            let retry = error.retryAfterSeconds.map { (seconds: Double) -> String in "; Retry after \(seconds) seconds" } ?? ""
            throw SharingLabError.refused("<CKError code: \"text left out\" (\(error.errorCode)/0)\(retry)>")
        }
    }

    // MARK: Ending a chapter

    /// Deletes the chapter's zone at `stopAt`, and beside it, from the same
    /// app, the command named by `with` (its own arguments are in this one).
    private func stopWhile(_ command: SharingLabCommand, in container: CKContainer) async throws -> [String: SharingLabValue] {
        let chapter = try command.argument("chapter")
        guard chapter.hasPrefix(SharingLabGateProbe.zonePrefix) else { throw SharingLabError.refused("not a chapter of this probe") }
        guard let stopAt = Int(try command.argument("stopAt")) else { throw SharingLabError.refused("stopAt is not a time") }
        let zoneID = CKRecordZone.ID(zoneName: chapter, ownerName: CKCurrentUserDefaultName)
        let cloud = self.cloud
        var beside: Task<SharingLabValue, Never>?
        if let name = command.args["with"] {
            let inner = SharingLabCommand(id: command.id, op: name, args: command.args)
            beside = Task { @MainActor () -> SharingLabValue in
                do {
                    if SharingLabGateProbe.operations.contains(name) {
                        return .object(try await SharingLabGateProbe(cloud: cloud).perform(inner))
                    }
                    return .object(try await SharingLabRequestProbe(cloud: cloud).perform(inner))
                } catch {
                    return .object(["failed": .string(String(describing: error))])
                }
            }
        }
        await SharingLabGateProbe.wait(until: stopAt)
        let started = SharingLabGateProbe.now
        var code = 0
        do {
            _ = try await container.privateCloudDatabase.deleteRecordZone(withID: zoneID)
        } catch {
            code = SharingLabGateProbe.code(error)
        }
        let stopped: [String: SharingLabValue] = ["code": .int(code), "started": .int(started), "ended": .int(SharingLabGateProbe.now)]
        return ["stop": .object(stopped), "with": await beside?.value ?? .null]
    }

    private func holdLink(_ command: SharingLabCommand, in container: CKContainer) async throws -> [String: SharingLabValue] {
        guard let url = URL(string: try command.argument("url")) else { throw SharingLabError.refused("not a link") }
        let metadata: CKShare.Metadata = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CKShare.Metadata, Error>) in
            container.fetchShareMetadata(with: url) { metadata, error in
                if let metadata {
                    continuation.resume(returning: metadata)
                } else {
                    continuation.resume(throwing: error ?? SharingLabError.notFound("the share"))
                }
            }
        }
        let zoneID = metadata.share.recordID.zoneID
        guard zoneID.zoneName.hasPrefix(SharingLabGateProbe.zonePrefix) else { throw SharingLabError.refused("not a chapter of this probe") }
        SharingLabGateProbe.zones[zoneID.zoneName] = zoneID
        Self.links[zoneID.zoneName] = metadata
        return ["status": .int(metadata.participantStatus.rawValue)]
    }

    /// Accepts what `stopHoldLink` read, however old it is by now.
    private func accept(_ command: SharingLabCommand, in container: CKContainer) async throws -> [String: SharingLabValue] {
        guard let link = Self.links[try command.argument("chapter")] else {
            throw SharingLabError.notFound("a held link of this chapter")
        }
        if let at = command.args["at"].flatMap({ Int($0) }) { await SharingLabGateProbe.wait(until: at) }
        let started = SharingLabGateProbe.now
        var code = 0
        do {
            _ = try await container.accept(link)
        } catch {
            code = SharingLabGateProbe.code(error)
        }
        return ["code": .int(code), "started": .int(started), "ended": .int(SharingLabGateProbe.now)]
    }

    // MARK: Many pictures at once

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { (byte: UInt8) -> String in String(format: "%02x", byte) }.joined()
    }

    /// `count` made-up pictures, each with a word under it, and the person's
    /// record with a held tag, in one atomic request. Random bytes of 400 to
    /// 800 KB: a request of the size real copies would make. `cancelAfter`:
    /// milliseconds until the app gives up on it.
    private func saveMany(_ command: SharingLabCommand, in container: CKContainer) async throws -> [String: SharingLabValue] {
        let (database, zoneID) = try SharingLabGateProbe(cloud: cloud).place(command, in: container)
        let prefix = try command.argument("prefix")
        guard let count = Int(try command.argument("count")), (1...60).contains(count) else {
            throw SharingLabError.refused("count is 1 to 60")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "many-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var records: [CKRecord] = []
        var hashes: [String: SharingLabValue] = [:]
        var size = 0
        for index in 0..<count {
            let name = "\(prefix)-photo-\(index)"
            var bytes = Data(count: 400_000 + (index * 137_000) % 400_000)
            let filled = bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Int32 in
                SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
            }
            guard filled == errSecSuccess else { throw SharingLabError.refused("no random bytes") }
            let file = folder.appending(path: name)
            try bytes.write(to: file)
            hashes[name] = .string(Self.hash(bytes))
            size += bytes.count
            let photo = CKRecord(recordType: "PreviewAsset", recordID: CKRecord.ID(recordName: name, zoneID: zoneID))
            photo["preview"] = CKAsset(fileURL: file)
            let word = CKRecord(recordType: "Memory", recordID: CKRecord.ID(recordName: "\(prefix)-word-\(index)", zoneID: zoneID))
            word["text"] = "Synthetic words \(index)"
            word["mediaID"] = name
            records += [photo, word]
        }
        records.append(try SharingLabGateProbe.gate(held: command.argument("tag"), value: command.argument("value")))
        let operation = SharingLabGateProbe.request(saving: records, limit: 840)
        if let cancelAfter = command.args["cancelAfter"].flatMap({ Int($0) }) {
            Task {
                try? await Task.sleep(for: .milliseconds(cancelAfter))
                operation.cancel()
            }
        }
        let outcome = await SharingLabGateProbe.send(operation, to: database, patience: 870)
        return ["request": outcome.value, "hashes": .object(hashes), "bytes": .int(size)]
    }

    /// The whole zone, and of the pictures whose names begin with `prefix`
    /// also the bytes: their hash, or why there is none.
    private func readMany(_ command: SharingLabCommand, in container: CKContainer) async throws -> [String: SharingLabValue] {
        let (database, zoneID) = try SharingLabGateProbe(cloud: cloud).place(command, in: container)
        let prefix = try command.argument("prefix")
        let started = SharingLabGateProbe.now
        var texts: [String: SharingLabValue] = [:]
        var pictures: [String: SharingLabValue] = [:]
        var pages = 0
        var token: CKServerChangeToken?
        while true {
            let page = try await database.recordZoneChanges(inZoneWith: zoneID, since: token, desiredKeys: ["name", "text"])
            for (id, result) in page.modificationResultsByID {
                let record = try result.get().record
                texts[id.recordName] = .string((record["name"] as? String) ?? (record["text"] as? String) ?? "")
            }
            for deletion in page.deletions { texts[deletion.recordID.recordName] = nil }
            pages += 1
            token = page.changeToken
            if !page.moreComing { break }
        }
        let listed = SharingLabGateProbe.now
        // One by one, so that no other round's pictures are loaded again.
        for name in texts.keys.sorted() where name.hasPrefix("\(prefix)-photo-") {
            let record = try await database.record(for: CKRecord.ID(recordName: name, zoneID: zoneID))
            if let url = (record["preview"] as? CKAsset)?.fileURL, let bytes = try? Data(contentsOf: url) {
                pictures[name] = .string(Self.hash(bytes))
            } else {
                pictures[name] = .string("no bytes")
            }
        }
        return ["texts": .object(texts), "pictures": .object(pictures), "pages": .int(pages),
                "started": .int(started), "listed": .int(listed), "ended": .int(SharingLabGateProbe.now)]
    }
}
#endif
