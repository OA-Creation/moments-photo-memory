// high-risk: sharing: the sharing lab's own requests to a made-up chapter zone, to learn what iCloud does with an old tag
#if DEBUG
import CloudKit
import CryptoKit
import Foundation
import MomentsCore

/// Asks iCloud what sharing among several people in one zone may rest on, with
/// none of the app's sharing code: is a save with an old tag refused, also for the
/// gate alone; can a request still land once the gate has changed; does a
/// read begun after a gate save show everything that landed before it.
///
/// It only sends and reports. What counts as good is decided in
/// `scripts/sharing_lab.py` (`FriendGateScenario`), which is tested against a
/// made-up iCloud that misbehaves. Only through the lab's mailbox, in
/// CloudKit's development environment, on made-up words and random bytes, in
/// record types and fields that exist (`Trip.name`, `Memory.text`,
/// `PreviewAsset.preview`).
@MainActor
struct SharingLabGateProbe {
    static let operations: Set<String> = [
        "gateChapter", "gateInvite", "gateJoin", "gateLeave", "gateMe", "gateRead", "gateSave", "gateRace",
        "gateLeaveWhile",
    ]
    nonisolated static let zonePrefix = SharingController.labChapterZonePrefix + "gate-"

    /// The app's own iCloud container; nil while signed out.
    let cloud: () -> CKContainer?

    /// Gates as an earlier read or save returned them, by the script's label:
    /// system fields only, archived, as a device keeps a tag on disk.
    private static var held: [String: Data] = [:]
    static var zones: [String: CKRecordZone.ID] = [:]
    private static var me: String?

    func perform(_ command: SharingLabCommand) async throws -> [String: SharingLabValue] {
        guard let cloud = cloud() else { throw SharingLabError.refused("iCloud is not ready") }
        defer { if command.op == "gateJoin" { SharingLabRequestProbe.note(nil) } }
        switch command.op {
        case "gateChapter": return try await makeChapter(command, in: cloud)
        case "gateInvite": return try await invite(command, in: cloud)
        case "gateJoin": return try await join(command, in: cloud)
        case "gateLeave": return try await leave(command, in: cloud)
        case "gateMe":
            let id = try await cloud.userRecordID().recordName
            Self.me = id
            return ["gate": .string(Self.gateName(chapter: try command.argument("chapter"), user: id))]
        case "gateRead": return try await read(command, in: cloud)
        case "gateSave": return try await save(command, in: cloud)
        case "gateRace": return try await race(command, in: cloud)
        case "gateLeaveWhile": return try await leaveWhile(command, in: cloud)
        default: throw SharingLabError.unknownOperation(command.op)
        }
    }

    /// The name of a person's gate: the one record that person's requests carry. The account's ID itself never
    /// leaves the app.
    static func gateName(chapter: String, user: String) -> String {
        let digest = SHA256.hash(data: Data((chapter + "\n" + user).utf8))
        return "gate-" + digest.map { (byte: UInt8) -> String in String(format: "%02x", byte) }.joined()
    }

    // MARK: The chapter

    private func makeChapter(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let zone = CKRecordZone(zoneName: Self.zonePrefix + UUID().uuidString.lowercased())
        let database = cloud.privateCloudDatabase
        let made = try await database.modifyRecordZones(saving: [zone], deleting: [])
        if case .failure(let error)? = made.saveResults[zone.zoneID] { throw error }
        let share = CKShare(recordZoneID: zone.zoneID)
        share.publicPermission = .none
        share[CKShare.SystemFieldKey.title] = "Synthetic chapter" as NSString
        // As the app does (`savedShare`, `labAddParticipant`): the share is
        // saved alone first, the person is added in a second save.
        var answer = try await add(account: command.argument("account"), to: saved(share, in: cloud), in: cloud)
        Self.zones[zone.zoneID.zoneName] = zone.zoneID
        answer["chapter"] = .string(zone.zoneID.zoneName)
        return answer
    }

    /// Invites somebody who has left once more.
    private func invite(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let zoneID = CKRecordZone.ID(zoneName: try command.argument("chapter"), ownerName: CKCurrentUserDefaultName)
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        guard var share = try await cloud.privateCloudDatabase.record(for: shareID) as? CKShare else {
            throw SharingLabError.notFound("the chapter's share")
        }
        let before = share.participants.filter { (person: CKShare.Participant) -> Bool in person.role != .owner }
        if !before.isEmpty {
            for person in before { share.removeParticipant(person) }
            share = try await saved(share, in: cloud)
        }
        return try await add(account: command.argument("account"), to: share, in: cloud)
    }

    /// `known`: the lookup found an iCloud account for the address;
    /// `matched`: the saved share names one. Apple's meaning of error 33: an
    /// invited address belongs to no iCloud account.
    private func add(account: String, to share: CKShare, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let person = try await SharingController.labParticipant(account: account, in: cloud)
        person.permission = .readWrite
        share.addParticipant(person)
        let known = person.userIdentity.hasiCloudAccount
        let current = try await saved(share, in: cloud)
        guard let url = current.url else { throw SharingLabError.notFound("the share's link") }
        let matched = current.participants.contains { (one: CKShare.Participant) -> Bool in
            one.role != .owner && one.userIdentity.userRecordID != nil
        }
        return ["url": .string(url.absoluteString), "known": .bool(known), "matched": .bool(matched)]
    }

    private func saved(_ share: CKShare, in cloud: CKContainer) async throws -> CKShare {
        let answer = try await cloud.privateCloudDatabase.modifyRecords(saving: [share], deleting: [])
        guard let result = answer.saveResults[share.recordID], let saved = try result.get() as? CKShare else {
            throw SharingLabError.notFound("the saved share")
        }
        return saved
    }

    private func join(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        guard let url = URL(string: try command.argument("url")) else { throw SharingLabError.refused("not a link") }
        let chapter = try command.argument("chapter")
        let metadata = try await Self.metadata(for: url, in: cloud)
        _ = try Self.isNamed(metadata, chapter: chapter)
        guard Self.isInvited(metadata) else {
            // In the form the script tries again after.
            throw SharingLabError.refused("<CKError code: \"said by the probe: the link does not show the invitation yet\" (33/0)>")
        }
        SharingLabRequestProbe.note("accepting an invitation")
        _ = try await cloud.accept(metadata)
        guard try await Self.entered(chapter, by: metadata, in: cloud) else { throw SharingLabError.notFound("the chapter just joined") }
        return ["chapter": .string(chapter)]
    }

    // MARK: A link, before this account is in

    /// Zones as links named them when that was not the chapter's own name.
    static var toldZones: [String: CKRecordZone.ID] = [:]
    /// Chapters whose zone in `zones` is only put together, from the name the
    /// command gives; the value: whether the link told the owner's ID.
    static var guessed: [String: Bool] = [:]

    static func metadata(for url: URL, in cloud: CKContainer) async throws -> CKShare.Metadata {
        SharingLabRequestProbe.note("reading what a link says")
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CKShare.Metadata, Error>) in
            cloud.fetchShareMetadata(with: url) { metadata, error in
                if let metadata {
                    continuation.resume(returning: metadata)
                } else {
                    continuation.resume(throwing: error ?? SharingLabError.notFound("the share"))
                }
            }
        }
    }

    /// Apple: accept when the status is pending. What CloudKit does with the
    /// emptied metadata of somebody who is not in is only for `askOpen` to try.
    static func isInvited(_ metadata: CKShare.Metadata) -> Bool {
        metadata.participantStatus == .pending || metadata.participantStatus == .accepted
    }

    /// Whether another person's zone can be asked for by this ID. To somebody
    /// who is not in, iCloud gives an empty owner name, and `CKRecordZone.ID`
    /// ends the app on an empty name: an Objective-C exception, which Swift
    /// can't catch (12-30). Nothing a link says goes into an ID without this.
    static func isUsable(zoneName: String, ownerName: String) -> Bool {
        !zoneName.isEmpty && !ownerName.isEmpty && ownerName != CKCurrentUserDefaultName
    }

    /// Whether the link names the chapter's zone as it is called. To somebody
    /// who is not in, iCloud gives another name (12-30), so the chapter is
    /// known by the command: the script sends the link and the chapter that
    /// the owner's app answered together. Refuses every space the app itself
    /// makes, any other chapter, and a title no probe gives.
    static func isNamed(_ metadata: CKShare.Metadata, chapter: String) throws -> Bool {
        let told = metadata.share.recordID.zoneID
        guard chapter.hasPrefix(zonePrefix) else { throw SharingLabError.refused("not a chapter of this probe") }
        let usable = isUsable(zoneName: told.zoneName, ownerName: told.ownerName)
        if told.zoneName == chapter {
            if usable {
                zones[chapter] = told
                guessed[chapter] = nil
            }
            return true
        }
        let title = metadata.share[CKShare.SystemFieldKey.title] as? String
        guard !told.zoneName.hasPrefix("moments"), title?.hasPrefix("Synthetic chapter") ?? true else {
            throw SharingLabError.refused("the link belongs to another space")
        }
        toldZones[chapter] = usable ? told : nil
        // The best try somebody has who learned the name another way.
        let known = metadata.ownerIdentity.userRecordID?.recordName ?? ""
        let ownerKnown = isUsable(zoneName: chapter, ownerName: known)
        let owner = ownerKnown ? known : told.ownerName
        if isUsable(zoneName: chapter, ownerName: owner), zones[chapter] == nil || (guessed[chapter] == false && ownerKnown) {
            zones[chapter] = CKRecordZone.ID(zoneName: chapter, ownerName: owner)
            guessed[chapter] = ownerKnown
        }
        return false
    }

    /// After accepting: finds the chapter's zone among the shared ones, for up
    /// to 30 s, when the link did not name it.
    static func entered(_ chapter: String, by metadata: CKShare.Metadata, in cloud: CKContainer) async throws -> Bool {
        let told = metadata.share.recordID.zoneID
        if told.zoneName == chapter, isUsable(zoneName: told.zoneName, ownerName: told.ownerName) { return true }
        var failure: Error?
        for attempt in 0..<15 {
            if attempt > 0 { try await Task.sleep(for: .seconds(2)) }
            do {
                let shared = try await cloud.sharedCloudDatabase.allRecordZones()
                failure = nil
                if let zone = shared.first(where: { (one: CKRecordZone) -> Bool in one.zoneID.zoneName == chapter }) {
                    zones[chapter] = zone.zoneID
                    guessed[chapter] = nil
                    return true
                }
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        return false
    }

    private func leave(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let (database, zoneID) = try place(command, in: cloud)
        guard zoneID.ownerName != CKCurrentUserDefaultName else { throw SharingLabError.refused("this account owns the chapter") }
        _ = try await database.deleteRecord(withID: CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID))
        return [:]
    }

    func place(_ command: SharingLabCommand, in cloud: CKContainer) throws -> (CKDatabase, CKRecordZone.ID) {
        let chapter = try command.argument("chapter")
        guard chapter.hasPrefix(Self.zonePrefix), let zoneID = Self.zones[chapter] else {
            throw SharingLabError.notFound("a chapter made or joined in this start of the app")
        }
        let isOwn = zoneID.ownerName == CKCurrentUserDefaultName
        return (isOwn ? cloud.privateCloudDatabase : cloud.sharedCloudDatabase, zoneID)
    }

    // MARK: Reading

    private struct Page {
        var records: [String: CKRecord] = [:]
        var pages = 0
        var started = 0
        var ended = 0
    }

    /// The whole zone from its beginning to its end; throws if any page or
    /// record cannot be read.
    private static func readAll(_ zoneID: CKRecordZone.ID, of database: CKDatabase, pageSize: Int?) async throws -> Page {
        var out = Page()
        out.started = now
        var token: CKServerChangeToken?
        while true {
            let page = try await database.recordZoneChanges(
                inZoneWith: zoneID, since: token, desiredKeys: ["name", "text"], resultsLimit: pageSize
            )
            for (id, result) in page.modificationResultsByID { out.records[id.recordName] = try result.get().record }
            for deletion in page.deletions { out.records[deletion.recordID.recordName] = nil }
            out.pages += 1
            token = page.changeToken
            if !page.moreComing { break }
        }
        out.ended = now
        return out
    }

    private func read(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let (database, zoneID) = try place(command, in: cloud)
        let page = try await Self.readAll(zoneID, of: database, pageSize: command.args["pageSize"].flatMap { Int($0) })
        if let label = command.args["hold"] {
            guard let gate = page.records[try command.argument("gate")] else { throw SharingLabError.notFound("the gate") }
            Self.held[label] = Self.archived(gate)
        }
        return try await describe(page, in: cloud)
    }

    private func describe(_ page: Page, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let me: String
        if let known = Self.me { me = known } else { me = try await cloud.userRecordID().recordName }
        Self.me = me
        let chapter = page.records.values.first?.recordID.zoneID.zoneName ?? ""
        func person(_ id: CKRecord.ID?) -> SharingLabValue {
            guard let id else { return .null }
            let isMe = id.recordName == CKCurrentUserDefaultName
            return .object([
                "gate": .string(Self.gateName(chapter: chapter, user: isMe ? me : id.recordName)),
                "saidAsMe": .bool(isMe),
            ])
        }
        let share = page.records.values.compactMap { (record: CKRecord) -> CKShare? in record as? CKShare }.first
        let members: [SharingLabValue] = (share?.participants ?? []).map { (member: CKShare.Participant) -> SharingLabValue in
            person(member.userIdentity.userRecordID)
        }
        let records: [SharingLabValue] = page.records.values.filter { !($0 is CKShare) }
            .sorted { $0.recordID.recordName < $1.recordID.recordName }
            .map { (record: CKRecord) -> SharingLabValue in
                .object([
                    "name": .string(record.recordID.recordName),
                    "text": .optional((record["name"] as? String) ?? (record["text"] as? String)),
                    "by": person(record.creatorUserRecordID),
                    "changedBy": person(record.lastModifiedUserRecordID),
                ])
            }
        return ["records": .array(records), "members": .array(members), "pages": .int(page.pages),
                "started": .int(page.started), "ended": .int(page.ended)]
    }

    // MARK: Saving

    /// What iCloud said, record by record: 0 saved or deleted, else the
    /// CKError's code; a record it said nothing about is missing.
    struct Outcome {
        var saved: [String: Int] = [:]
        var deleted: [String: Int] = [:]
        /// The code for the whole request; -2 when no answer came at all.
        var whole = -2
        var retryAfter: Double?
        var started = 0
        var ended = 0
        var records: [String: CKRecord] = [:]

        var value: SharingLabValue {
            .object([
                "saved": .object(saved.mapValues { (code: Int) -> SharingLabValue in .int(code) }),
                "deleted": .object(deleted.mapValues { (code: Int) -> SharingLabValue in .int(code) }),
                "whole": .int(whole), "retryAfter": retryAfter.map { SharingLabValue.number($0) } ?? .null,
                "started": .int(started), "ended": .int(ended),
            ])
        }
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var outcome = Outcome()
        private var continuation: CheckedContinuation<Outcome, Never>?

        func begin(_ continuation: CheckedContinuation<Outcome, Never>) {
            lock.lock()
            defer { lock.unlock() }
            outcome.started = SharingLabGateProbe.now
            self.continuation = continuation
        }

        func note(_ change: (inout Outcome) -> Void) {
            lock.lock()
            defer { lock.unlock() }
            change(&outcome)
        }

        /// Answers once; later calls do nothing.
        func finish(_ change: (inout Outcome) -> Void) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            if waiting != nil {
                change(&outcome)
                outcome.ended = SharingLabGateProbe.now
            }
            let answer = outcome
            lock.unlock()
            waiting?.resume(returning: answer)
        }
    }

    nonisolated static var now: Int { Int(Date().timeIntervalSince1970 * 1000) }

    nonisolated static func code(_ error: Error) -> Int { (error as? CKError)?.errorCode ?? -1 }

    /// One atomic request. `force` ignores the tags, as the check of the
    /// check: that is what an iCloud without the rule would look like.
    /// `limit`: seconds until CloudKit gives up on it.
    static func request(
        saving: [CKRecord], deleting: [CKRecord.ID] = [], force: Bool = false, atomic: Bool = true, limit: TimeInterval = 80
    ) -> CKModifyRecordsOperation {
        let operation = CKModifyRecordsOperation(recordsToSave: saving, recordIDsToDelete: deleting)
        operation.savePolicy = force ? .allKeys : .ifServerRecordUnchanged
        operation.isAtomic = atomic
        let configuration = CKOperation.Configuration()
        configuration.qualityOfService = .userInitiated
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = limit
        operation.configuration = configuration
        return operation
    }

    nonisolated static func send(
        _ operation: CKModifyRecordsOperation, to database: CKDatabase, patience: TimeInterval = 90
    ) async -> Outcome {
        let collector = Collector()
        let onlyRecord: String? = {
            let names = (operation.recordsToSave ?? []).map { (record: CKRecord) -> String in record.recordID.recordName }
            return names.count == 1 && (operation.recordIDsToDelete ?? []).isEmpty ? names[0] : nil
        }()
        operation.perRecordSaveBlock = { (id: CKRecord.ID, result: Result<CKRecord, Error>) in
            collector.note { (outcome: inout Outcome) in
                switch result {
                case .success(let record):
                    outcome.saved[id.recordName] = 0
                    outcome.records[id.recordName] = record
                case .failure(let error):
                    outcome.saved[id.recordName] = Self.code(error)
                }
            }
        }
        operation.perRecordDeleteBlock = { (id: CKRecord.ID, result: Result<Void, Error>) in
            collector.note { (outcome: inout Outcome) in
                switch result {
                case .success: outcome.deleted[id.recordName] = 0
                case .failure(let error): outcome.deleted[id.recordName] = Self.code(error)
                }
            }
        }
        operation.modifyRecordsResultBlock = { (result: Result<Void, Error>) in
            collector.finish { (outcome: inout Outcome) in
                switch result {
                case .success:
                    outcome.whole = 0
                case .failure(let error):
                    outcome.whole = Self.code(error)
                    outcome.retryAfter = (error as? CKError)?.retryAfterSeconds
                    if let only = onlyRecord, outcome.saved[only] == nil, outcome.whole == CKError.Code.serverRecordChanged.rawValue {
                        outcome.saved[only] = outcome.whole
                    }
                }
            }
        }
        // A request that never answers is itself an answer: "none".
        let watch = Task.detached {
            try? await Task.sleep(for: .seconds(patience))
            collector.finish { (_: inout Outcome) in }
        }
        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
            collector.begin(continuation)
            database.add(operation)
        }
        watch.cancel()
        return outcome
    }

    static func archived(_ record: CKRecord) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    /// The gate with the tag held under `label`, never a newer one.
    static func gate(held label: String, value: String) throws -> CKRecord {
        let record = try record(held: label)
        record["name"] = value
        return record
    }

    private static func record(held label: String) throws -> CKRecord {
        guard let data = held[label] else { throw SharingLabError.notFound("a gate held as \(label)") }
        return try unarchived(data)
    }

    static func unarchived(_ data: Data) throws -> CKRecord {
        let coder = try NSKeyedUnarchiver(forReadingFrom: data)
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        guard let record = CKRecord(coder: coder) else { throw SharingLabError.notFound("a gate in what was held") }
        return record
    }

    /// The new records the command names: made-up words, or random bytes the
    /// size of a small photo, so that the upload takes a moment.
    private static func content(_ command: SharingLabCommand, in zoneID: CKRecordZone.ID) throws -> [CKRecord] {
        var out: [CKRecord] = []
        if let name = command.args["word"] {
            let word = CKRecord(recordType: "Memory", recordID: CKRecord.ID(recordName: name, zoneID: zoneID))
            word["text"] = "Synthetic words " + name
            if let photo = command.args["under"] { word["mediaID"] = photo }
            out.append(word)
        }
        if let name = command.args["photo"] {
            let file = FileManager.default.temporaryDirectory.appending(path: "gate-probe-\(name)")
            var bytes = Data(count: 600_000)
            let filled = bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Int32 in
                SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
            }
            guard filled == errSecSuccess else { throw SharingLabError.refused("no random bytes") }
            try bytes.write(to: file)
            let photo = CKRecord(recordType: "PreviewAsset", recordID: CKRecord.ID(recordName: name, zoneID: zoneID))
            photo["preview"] = CKAsset(fileURL: file)
            out.append(photo)
        }
        return out
    }

    private static func removeFile(_ command: SharingLabCommand) {
        guard let name = command.args["photo"] else { return }
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appending(path: "gate-probe-\(name)"))
    }

    static func wait(until moment: Int) async {
        let left = moment - now
        if left > 0 { try? await Task.sleep(for: .milliseconds(left)) }
    }

    /// One request. `tag`: `new` makes the gate and must not find one; `fresh`
    /// reads the zone first and repeats while refused, as taking out does;
    /// any other word is a label of a held gate. `gate` left out: no gate in
    /// it. `at` is the moment to start, for two apps at once. `keep` holds
    /// the tag iCloud answered with. `thenRead` reads at once afterwards.
    /// `edit` changes a word held under that label to `editText`.
    private func save(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let (database, zoneID) = try place(command, in: cloud)
        let force = command.args["force"] == "true"
        let deleting = (command.args["delete"] ?? "").split(separator: ",").map { (name: Substring) -> CKRecord.ID in
            CKRecord.ID(recordName: String(name), zoneID: zoneID)
        }
        var content = try Self.content(command, in: zoneID)
        defer { Self.removeFile(command) }
        if let label = command.args["edit"] {
            // Other words in a record that was read before, with its tag from then.
            let word = try Self.record(held: label)
            word["text"] = try command.argument("editText")
            content.append(word)
        }
        let tag = command.args["tag"] ?? ""
        let value = command.args["value"] ?? ""
        if let at = command.args["at"].flatMap({ Int($0) }) { await Self.wait(until: at) }

        var tries: [SharingLabValue] = []
        var outcome = Outcome()
        while true {
            var saving = content
            var seen: [String: SharingLabValue] = [:]
            if let name = command.args["gate"] {
                guard !value.isEmpty else { throw SharingLabError.missingArgument("value") }
                switch tag {
                case "new":
                    let made = CKRecord(recordType: "Trip", recordID: CKRecord.ID(recordName: name, zoneID: zoneID))
                    made["name"] = value
                    saving.append(made)
                case "fresh":
                    guard let current = try await Self.readAll(zoneID, of: database, pageSize: nil).records[name] else {
                        throw SharingLabError.notFound("the gate")
                    }
                    Self.held["fresh"] = Self.archived(current)
                    seen = ["readText": .optional(current["name"] as? String), "readTag": .optional(current.recordChangeTag)]
                    saving.append(try Self.gate(held: "fresh", value: value))
                default:
                    saving.append(try Self.gate(held: tag, value: value))
                }
            }
            let operation = Self.request(saving: saving, deleting: deleting, force: force, atomic: command.args["atomic"] != "false")
            outcome = await Self.send(operation, to: database)
            if case .object(let answered) = outcome.value {
                tries.append(.object(answered.merging(seen) { (one: SharingLabValue, _: SharingLabValue) -> SharingLabValue in one }))
            }
            let refused = command.args["gate"].map { outcome.saved[$0] == CKError.Code.serverRecordChanged.rawValue } ?? false
            guard tag == "fresh", refused, tries.count < 10 else { break }
        }
        if let label = command.args["keep"], let name = command.args["gate"], let record = outcome.records[name] {
            Self.held[label] = Self.archived(record)
        }
        var out: [String: SharingLabValue] = ["request": outcome.value, "tries": .array(tries)]
        if command.args["thenRead"] == "true" {
            out["read"] = await readForAnswer(command, zoneID, database, cloud)
        }
        return out
    }

    /// Two requests of one app with the SAME held tag: the act with its
    /// content, and the gate alone (`settle`). `actAfter`, `settleAfter` and
    /// `cancelAfter` are milliseconds from now; the last cancels the act, as
    /// when the app gives up on it. The read begins once the settle request
    /// has its answer, whether or not the act has one.
    private func race(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let (database, zoneID) = try place(command, in: cloud)
        let tag = try command.argument("tag")
        func milliseconds(_ name: String) throws -> Int {
            guard let value = Int(try command.argument(name)), value >= 0 else { throw SharingLabError.refused("\(name) is not a time") }
            return value
        }
        let actAfter = try milliseconds("actAfter"), settleAfter = try milliseconds("settleAfter")
        let cancelAfter: Int? = command.args["cancelAfter"] == nil ? nil : try milliseconds("cancelAfter")
        let content = try Self.content(command, in: zoneID)
        defer { Self.removeFile(command) }
        let act = Self.request(saving: content + [try Self.gate(held: tag, value: command.argument("value"))])
        let settle = Self.request(saving: [try Self.gate(held: tag, value: command.argument("settleValue"))])
        let zero = Self.now
        let acting = Task { () -> Outcome in
            await Self.wait(until: zero + actAfter)
            return await Self.send(act, to: database)
        }
        if let cancelAfter {
            Task {
                await Self.wait(until: zero + cancelAfter)
                act.cancel()
            }
        }
        await Self.wait(until: zero + settleAfter)
        let settled = await Self.send(settle, to: database)
        let read = await readForAnswer(command, zoneID, database, cloud)
        let acted = await acting.value
        return ["act": acted.value, "settle": settled.value, "read": read]
    }

    /// An upload with a held tag and, from the same app, leaving the share:
    /// `actAfter` and `leaveAfter` are milliseconds from now.
    private func leaveWhile(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let (database, zoneID) = try place(command, in: cloud)
        guard zoneID.ownerName != CKCurrentUserDefaultName else { throw SharingLabError.refused("this account owns the chapter") }
        guard let actAfter = Int(try command.argument("actAfter")), let leaveAfter = Int(try command.argument("leaveAfter")) else {
            throw SharingLabError.refused("actAfter and leaveAfter are milliseconds")
        }
        let content = try Self.content(command, in: zoneID)
        defer { Self.removeFile(command) }
        let act = Self.request(saving: content + [try Self.gate(held: command.argument("tag"), value: command.argument("value"))])
        let zero = Self.now
        let acting = Task { () -> Outcome in
            await Self.wait(until: zero + actAfter)
            return await Self.send(act, to: database)
        }
        await Self.wait(until: zero + leaveAfter)
        let started = Self.now
        var code = 0
        do {
            _ = try await database.deleteRecord(withID: CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID))
        } catch {
            code = Self.code(error)
        }
        let left: [String: SharingLabValue] = ["code": .int(code), "started": .int(started), "ended": .int(Self.now)]
        return ["act": await acting.value.value, "left": .object(left)]
    }

    /// A read that fails is said, not thrown: the requests before it count.
    private func readForAnswer(
        _ command: SharingLabCommand, _ zoneID: CKRecordZone.ID, _ database: CKDatabase, _ cloud: CKContainer
    ) async -> SharingLabValue {
        do {
            let page = try await Self.readAll(zoneID, of: database, pageSize: command.args["pageSize"].flatMap { Int($0) })
            return .object(try await describe(page, in: cloud))
        } catch {
            return .object(["failed": .int(Self.code(error))])
        }
    }
}
#endif
