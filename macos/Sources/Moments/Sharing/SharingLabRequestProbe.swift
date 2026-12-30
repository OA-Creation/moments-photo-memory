// high-risk: sharing: the sharing lab's own requests to join a made-up chapter, to learn who can read what and when
#if DEBUG
import CloudKit
import Foundation
import MomentsCore

/// Asks iCloud what a link does for somebody nobody invited, when the share
/// lets people ask for access (macOS 26): what opening it shows, whether the
/// request reaches the owner, and what can be read before and after the
/// owner's answer. Like `SharingLabGateProbe` it only sends and reports, with
/// none of the app's sharing code; `scripts/sharing_lab.py`
/// (`FriendMoreScenario`) judges. Never a person's name or address: only
/// whether there is one. One account ID goes out, the owner's own, for the
/// other test account's read by real names; the script keeps it out of reports.
@MainActor
struct SharingLabRequestProbe {
    static let operations: Set<String> = [
        "askChapter", "askOpen", "askAccess", "askRequest", "askList", "askAnswer", "askStop",
        "askHold", "askTouch", "askMixed",
    ]

    /// The app's own iCloud container; nil while signed out.
    let cloud: () -> CKContainer?

    func perform(_ command: SharingLabCommand) async throws -> [String: SharingLabValue] {
        guard let cloud = cloud() else { throw SharingLabError.refused("iCloud is not ready") }
        guard #available(macOS 26.0, *) else { throw SharingLabError.refused("asking for access needs macOS 26") }
        defer { Self.note(nil) }
        do {
            return try await perform(command, with: cloud)
        } catch let error as CKError {
            // CloudKit's own words may quote whom it looked up. Only the code
            // goes out, in the form the script reads.
            let retry = error.retryAfterSeconds.map { (seconds: Double) -> String in "; Retry after \(seconds) seconds" } ?? ""
            throw SharingLabError.refused("<CKError code: \"text left out\" (\(error.errorCode)/0)\(retry)>")
        }
    }

    @available(macOS 26.0, *)
    private func perform(_ command: SharingLabCommand, with cloud: CKContainer) async throws -> [String: SharingLabValue] {
        switch command.op {
        case "askChapter": return try await makeChapter(command, in: cloud)
        case "askOpen": return try await open(command, in: cloud)
        case "askAccess": return try await access(command, in: cloud)
        case "askRequest": return try await request(command, in: cloud)
        case "askList": return Self.describe(try await share(command, in: cloud))
        case "askAnswer": return try await answer(command, in: cloud)
        case "askHold":
            Self.heldShares[command.args["label"] ?? ""] = try await share(command, in: cloud)
            return [:]
        case "askTouch":
            // Any change of the share, so that its held copy is an old one.
            let share = try await share(command, in: cloud)
            share[CKShare.SystemFieldKey.title] = ("Synthetic chapter " + UUID().uuidString) as NSString
            _ = try await save([share], in: cloud)
            return [:]
        case "askMixed": return try await mixed(command, in: cloud)
        case "askStop":
            _ = try await cloud.privateCloudDatabase.deleteRecordZone(withID: try ownZone(command))
            return [:]
        default: throw SharingLabError.unknownOperation(command.op)
        }
    }

    /// What comes next, written down before it runs: CloudKit ends the app
    /// where it doesn't allow something, and the script reads this then
    /// (`Device.last_step`). Nil once a command is over.
    static func note(_ step: String?) {
        guard let file = SharingLab.folder?.appendingPathComponent("last-step.txt") else { return }
        if let step {
            try? Data(step.utf8).write(to: file)
        } else {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: The owner

    /// A chapter with one word in it, shared with nobody. `requests` says
    /// whether the share lets people ask. Apple: only the owner may set that,
    /// CloudKit throws for others. Without `InProcessShareAccessRequests` in
    /// the entitlements CloudKit ends the app here (12-30), whichever copy it
    /// is set on. `order` says which copy that is: the one iCloud
    /// answers the first save with (`saved`), the one read after it
    /// (`fetched`), or the `unsaved` one.
    @available(macOS 26.0, *)
    private func makeChapter(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let database = cloud.privateCloudDatabase
        let zone = CKRecordZone(zoneName: SharingLabGateProbe.zonePrefix + UUID().uuidString.lowercased())
        let made = try await database.modifyRecordZones(saving: [zone], deleting: [])
        if case .failure(let error)? = made.saveResults[zone.zoneID] { throw error }
        let share = CKShare(recordZoneID: zone.zoneID)
        share.publicPermission = .none
        let requests = try command.argument("requests") == "true"
        let order = command.args["order"] ?? "fetched"
        guard ["fetched", "saved", "unsaved"].contains(order) else { throw SharingLabError.refused("no such order: \(order)") }
        if requests, order == "unsaved" { Self.allowRequests(on: share, order: order) }
        share[CKShare.SystemFieldKey.title] = "Synthetic chapter" as NSString
        let word = CKRecord(recordType: "Memory", recordID: CKRecord.ID(recordName: try command.argument("word"), zoneID: zone.zoneID))
        word["text"] = "Synthetic words"
        Self.note("the first save of the share")
        var saved = try await save([share, word], in: cloud)
        if requests, order != "unsaved" {
            Self.note("reading the share again")
            let record: CKRecord? = order == "saved" ? saved[CKRecordNameZoneWideShare]
                : try await cloud.privateCloudDatabase.record(for: share.recordID)
            guard let current = record as? CKShare else { throw SharingLabError.notFound("the saved share") }
            Self.allowRequests(on: current, order: order)
            Self.note("the second save of the share, which lets people ask (\(order))")
            saved = try await save([current], in: cloud)
        }
        guard let share = saved[CKRecordNameZoneWideShare] as? CKShare, let url = share.url else {
            throw SharingLabError.notFound("the share's link")
        }
        SharingLabGateProbe.zones[zone.zoneID.zoneName] = zone.zoneID
        var out = Self.describe(share)
        out["chapter"] = .string(zone.zoneID.zoneName)
        out["url"] = .string(url.absoluteString)
        out["ownerID"] = .string(try await cloud.userRecordID().recordName)
        return out
    }

    @available(macOS 26.0, *)
    private static func allowRequests(on share: CKShare, order: String) {
        let role = share.currentUserParticipant.map { (me: CKShare.Participant) -> String in String(me.role.rawValue) } ?? "none"
        note("allowsAccessRequests = true (\(order) share, own role \(role); 1 is the owner)")
        share.allowsAccessRequests = true
    }

    private func save(_ records: [CKRecord], in cloud: CKContainer) async throws -> [String: CKRecord] {
        let answer = try await cloud.privateCloudDatabase.modifyRecords(saving: records, deleting: [])
        var out: [String: CKRecord] = [:]
        for (id, result) in answer.saveResults { out[id.recordName] = try result.get() }
        return out
    }

    private func ownZone(_ command: SharingLabCommand) throws -> CKRecordZone.ID {
        let chapter = try command.argument("chapter")
        guard chapter.hasPrefix(SharingLabGateProbe.zonePrefix) else { throw SharingLabError.refused("not a chapter of this probe") }
        return CKRecordZone.ID(zoneName: chapter, ownerName: CKCurrentUserDefaultName)
    }

    private func share(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> CKShare {
        let id = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: try ownZone(command))
        guard let share = try await cloud.privateCloudDatabase.record(for: id) as? CKShare else {
            throw SharingLabError.notFound("the chapter's share")
        }
        return share
    }

    /// Who asks and who is in, by the name of their gate.
    @available(macOS 26.0, *)
    private static func describe(_ share: CKShare) -> [String: SharingLabValue] {
        let chapter = share.recordID.zoneID.zoneName
        func gate(_ identity: CKUserIdentity) -> SharingLabValue {
            .optional(identity.userRecordID.map { (id: CKRecord.ID) -> String in
                SharingLabGateProbe.gateName(chapter: chapter, user: id.recordName)
            })
        }
        let requesters: [SharingLabValue] = share.requesters.map { (person: CKShare.AccessRequester) -> SharingLabValue in
            .object([
                "gate": gate(person.userIdentity),
                "hasName": .bool(person.userIdentity.nameComponents != nil),
                "hasEmail": .bool(person.participantLookupInfo.emailAddress != nil),
                "hasPhone": .bool(person.participantLookupInfo.phoneNumber != nil),
            ])
        }
        let others = share.participants.filter { (person: CKShare.Participant) -> Bool in person.role != .owner }
        let members: [SharingLabValue] = others.map { (person: CKShare.Participant) -> SharingLabValue in
            .object([
                "gate": gate(person.userIdentity),
                "status": .int(person.acceptanceStatus.rawValue),
                "permission": .int(person.permission.rawValue),
            ])
        }
        return ["requesters": .array(requesters), "members": .array(members),
                "requestsAllowed": .bool(share.allowsAccessRequests), "isPrivate": .bool(share.publicPermission == .none),
                "tag": .optional(share.recordChangeTag)]
    }

    /// `approve` or `deny` the one person who asked, whose gate the command
    /// names (`untold` when iCloud gives no ID); anybody else is left alone.
    @available(macOS 26.0, *)
    private func answer(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let share = try await share(command, in: cloud)
        let wanted = try command.argument("gate")
        let chapter = share.recordID.zoneID.zoneName
        let told = share.requesters.first?.userIdentity.userRecordID.map { (id: CKRecord.ID) -> String in
            SharingLabGateProbe.gateName(chapter: chapter, user: id.recordName)
        }
        guard share.requesters.count == 1, let person = share.requesters.first, (told ?? "untold") == wanted else {
            throw SharingLabError.refused("the one who asks is not the one the command names")
        }
        switch try command.argument("answer") {
        case "approve":
            let participant = try await Self.participant(for: person.participantLookupInfo, in: cloud)
            participant.permission = .readWrite
            share.addParticipant(participant)
        case "deny":
            share.denyRequesters([person])
        case let other:
            throw SharingLabError.refused("answer is approve or deny, not \(other)")
        }
        guard let saved = try await save([share], in: cloud)[CKRecordNameZoneWideShare] as? CKShare else {
            throw SharingLabError.notFound("the saved share")
        }
        return Self.describe(saved)
    }

    /// Shares as `askHold` read them, each for one `askMixed` that names the same `label`.
    private static var heldShares: [String: CKShare] = [:]

    /// Approves or removes a person and changes that person's record, in one
    /// atomic request, with the share and the record's tag held before.
    /// `person` is the gate iCloud tells for them, or `untold`.
    @available(macOS 26.0, *)
    private func mixed(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let zoneID = try ownZone(command)
        let label = command.args["label"] ?? ""
        guard let share = Self.heldShares[label], share.recordID.zoneID.zoneName == zoneID.zoneName else {
            throw SharingLabError.notFound("a held share of this chapter")
        }
        Self.heldShares[label] = nil
        let wanted = try command.argument("person")
        func told(_ identity: CKUserIdentity) -> String {
            guard let id = identity.userRecordID else { return "untold" }
            return SharingLabGateProbe.gateName(chapter: zoneID.zoneName, user: id.recordName)
        }
        let record = try SharingLabGateProbe.gate(held: command.argument("tag"), value: command.argument("value"))
        guard record.recordID.zoneID.zoneName == zoneID.zoneName, record.recordID.recordName == (try command.argument("gate")) else {
            throw SharingLabError.refused("the held record is not the one the command names")
        }
        switch try command.argument("answer") {
        case "approve":
            guard share.requesters.count == 1, let person = share.requesters.first, told(person.userIdentity) == wanted else {
                throw SharingLabError.refused("the one who asks is not the one the command names")
            }
            let participant = try await Self.participant(for: person.participantLookupInfo, in: cloud)
            participant.permission = .readWrite
            share.addParticipant(participant)
        case "remove":
            let others = share.participants.filter { (person: CKShare.Participant) -> Bool in person.role != .owner }
            guard others.count == 1, let person = others.first, told(person.userIdentity) == wanted else {
                throw SharingLabError.refused("the member is not the one the command names")
            }
            share.removeParticipant(person)
        case let other:
            throw SharingLabError.refused("answer is approve or remove, not \(other)")
        }
        let operation = SharingLabGateProbe.request(saving: [share, record])
        if let at = command.args["at"].flatMap({ Int($0) }) { await SharingLabGateProbe.wait(until: at) }
        return ["request": await SharingLabGateProbe.send(operation, to: cloud.privateCloudDatabase).value]
    }

    private final class Found: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<CKShare.Participant, Error>?
        func note(_ new: Result<CKShare.Participant, Error>) { lock.withLock { result = new } }
        var value: Result<CKShare.Participant, Error>? { lock.withLock { result } }
    }

    nonisolated private static func participant(for info: CKUserIdentity.LookupInfo, in cloud: CKContainer) async throws -> CKShare.Participant {
        // Read off somebody who only asks: nothing in it is promised.
        guard info.emailAddress != nil || info.phoneNumber != nil || info.userRecordID != nil else {
            throw SharingLabError.notFound("a way to look up the person who asked")
        }
        let found = Found()
        let operation = CKFetchShareParticipantsOperation(userIdentityLookupInfos: [info])
        operation.qualityOfService = .userInitiated
        operation.perShareParticipantResultBlock = { (_: CKUserIdentity.LookupInfo, result: Result<CKShare.Participant, Error>) in
            found.note(result)
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CKShare.Participant, Error>) in
            operation.fetchShareParticipantsResultBlock = { (whole: Result<Void, Error>) in
                switch (found.value, whole) {
                case (.success(let person)?, _): continuation.resume(returning: person)
                case (.failure(let error)?, _), (nil, .failure(let error)): continuation.resume(throwing: error)
                case (nil, .success): continuation.resume(throwing: SharingLabError.notFound("the person who asked"))
                }
            }
            cloud.add(operation)
        }
    }

    // MARK: The person with the link

    private func link(_ command: SharingLabCommand) throws -> URL {
        guard let url = URL(string: try command.argument("url")) else { throw SharingLabError.refused("not a link") }
        return url
    }

    /// Opens the link in code: what iCloud tells about the share, and, with
    /// `accept`, whether it lets this account in: `invited` tries only when
    /// the link shows a yes, `true` always. `lookedAt` and `accepted`
    /// are 0 or the error's code.
    private func open(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let url = try link(command)
        let metadata: CKShare.Metadata
        do {
            metadata = try await SharingLabGateProbe.metadata(for: url, in: cloud)
        } catch {
            return ["lookedAt": .int(SharingLabGateProbe.code(error))]
        }
        let chapter = try command.argument("chapter")
        // Also keeps a zone, so that `askAccess` can try one not listed.
        let told = metadata.share.recordID.zoneID
        let looks = "the link names the chapter: \(told.zoneName == chapter), zone name empty: \(told.zoneName.isEmpty), "
            + "owner name empty: \(told.ownerName.isEmpty), status \(metadata.participantStatus.rawValue)"
        Self.note("taking in what the link says (\(looks))")
        let named = try SharingLabGateProbe.isNamed(metadata, chapter: chapter)
        var out: [String: SharingLabValue] = [
            "lookedAt": .int(0),
            "status": .int(metadata.participantStatus.rawValue),
            "permission": .int(metadata.participantPermission.rawValue),
            "zoneNamed": .bool(named),
            "toldZoneEmpty": .bool(told.zoneName.isEmpty),
            "toldOwnerEmpty": .bool(told.ownerName.isEmpty),
            "ownerIDShown": .bool(metadata.ownerIdentity.userRecordID?.recordName.isEmpty == false),
            "titleShown": .bool(metadata.share[CKShare.SystemFieldKey.title] != nil),
            "ownerNameShown": .bool(metadata.ownerIdentity.nameComponents != nil),
        ]
        let accept = command.args["accept"]
        guard accept == "true" || (accept == "invited" && SharingLabGateProbe.isInvited(metadata)) else { return out }
        Self.note("accepting (\(looks))")
        do {
            _ = try await cloud.accept(metadata)
            out["accepted"] = .int(0)
        } catch {
            out["accepted"] = .int(SharingLabGateProbe.code(error))
            return out
        }
        do {
            out["zoneFound"] = .bool(try await SharingLabGateProbe.entered(chapter, by: metadata, in: cloud))
        } catch {
            out["zoneFound"] = .bool(false)
            out["listCode"] = .int(SharingLabGateProbe.code(error))
        }
        return out
    }

    /// Whether this account can read the chapter: is its zone among the
    /// shared ones, and what does a read of it give. `readCode` is 0, an
    /// error's code, or missing when there was no zone to try. `toldCode`:
    /// the same for the zone as the link named it, when that was not its name.
    /// `owner`: the owner's ID, so that somebody whom the link tells nothing
    /// still tries with the real names, as one who learned them elsewhere.
    private func access(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let chapter = try command.argument("chapter")
        let database = cloud.sharedCloudDatabase
        let listed = try await database.allRecordZones().map { (zone: CKRecordZone) -> CKRecordZone.ID in zone.zoneID }
            .first { (id: CKRecordZone.ID) -> Bool in id.zoneName == chapter }
        var out: [String: SharingLabValue] = ["listed": .bool(listed != nil)]
        if let told = SharingLabGateProbe.toldZones[chapter] {
            do {
                Self.note("reading the zone the link names")
                _ = try await database.recordZoneChanges(inZoneWith: told, since: nil)
                out["toldCode"] = .int(0)
            } catch {
                out["toldCode"] = .int(SharingLabGateProbe.code(error))
            }
        }
        if listed == nil, let owner = command.args["owner"], SharingLabGateProbe.isUsable(zoneName: chapter, ownerName: owner),
           SharingLabGateProbe.zones[chapter] == nil || SharingLabGateProbe.guessed[chapter] != nil {
            SharingLabGateProbe.zones[chapter] = CKRecordZone.ID(zoneName: chapter, ownerName: owner)
            SharingLabGateProbe.guessed[chapter] = true
        }
        guard let zoneID = listed ?? SharingLabGateProbe.zones[chapter] else { return out }
        if listed == nil, let ownerKnown = SharingLabGateProbe.guessed[chapter] { out["guessedWithOwner"] = .bool(ownerKnown) }
        do {
            Self.note("reading the chapter's zone (listed: \(listed != nil))")
            var names: [String] = []
            var token: CKServerChangeToken?
            while true {
                let page = try await database.recordZoneChanges(inZoneWith: zoneID, since: token)
                for (id, result) in page.modificationResultsByID where (try? result.get()) != nil { names.append(id.recordName) }
                token = page.changeToken
                if !page.moreComing { break }
            }
            out["readCode"] = .int(0)
            out["records"] = .array(names.sorted().map { (name: String) -> SharingLabValue in .string(name) })
            // For `gateSave` and `gateRead` once this account is in.
            SharingLabGateProbe.zones[chapter] = zoneID
            SharingLabGateProbe.guessed[chapter] = nil
        } catch {
            out["readCode"] = .int(SharingLabGateProbe.code(error))
        }
        return out
    }

    /// Asks the owner for access, with nothing but the link.
    @available(macOS 26.0, *)
    private func request(_ command: SharingLabCommand, in cloud: CKContainer) async throws -> [String: SharingLabValue] {
        let operation = CKShareRequestAccessOperation(shareURLs: [try link(command)])
        operation.qualityOfService = .userInitiated
        let one = Codes()
        operation.perShareAccessRequestResultBlock = { (_: URL, result: Result<Void, any Error>) in
            one.note(result)
        }
        let whole = await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
            operation.shareAccessRequestResultBlock = { (result: Result<Void, any Error>) in
                continuation.resume(returning: Codes.code(result))
            }
            cloud.add(operation)
        }
        return ["whole": .int(whole), "share": one.value.map { (code: Int) -> SharingLabValue in .int(code) } ?? .null]
    }

    private final class Codes: @unchecked Sendable {
        private let lock = NSLock()
        private var code: Int?
        func note(_ result: Result<Void, any Error>) { lock.withLock { code = Self.code(result) } }
        var value: Int? { lock.withLock { code } }
        static func code(_ result: Result<Void, any Error>) -> Int {
            switch result {
            case .success: return 0
            case .failure(let error): return SharingLabGateProbe.code(error)
            }
        }
    }
}
#endif
