// high-risk: sharing: the sharing lab's own look at how iCloud names the owner of a made-up chapter's zone
#if DEBUG
import CloudKit
import Foundation
import MomentsCore

/// How iCloud spells the owner in a zone's ID, for the chapter's owner: as
/// `CKCurrentUserDefaultName` or as the account's ID, in the share and in a
/// person's record, read in each way an app may read them (`friend-again`).
/// Only words go out ("placeholder", "account", "empty", "other"), never an
/// ID. `scripts/sharing_lab_friend_next.py` judges.
@MainActor
struct SharingLabSpellingProbe {
    static let operations: Set<String> = ["spellLook", "spellSend"]

    /// The app's own iCloud container; nil while signed out.
    let cloud: () -> CKContainer?

    /// One way to read: by record ID or in the zone's changes, with the owner
    /// asked for in one of the two spellings.
    private enum Way: String, CaseIterable {
        case recordPlaceholder = "record placeholder"
        case recordAccount = "record account"
        case changesPlaceholder = "changes placeholder"
        case changesAccount = "changes account"

        var asksByRecord: Bool { self == .recordPlaceholder || self == .recordAccount }
        var asksForAccount: Bool { self == .recordAccount || self == .changesAccount }
    }

    private struct Place {
        let database: CKDatabase
        let chapter: String
        let gate: String
        let account: String

        func zone(_ way: Way) -> CKRecordZone.ID {
            CKRecordZone.ID(zoneName: chapter, ownerName: way.asksForAccount ? account : CKCurrentUserDefaultName)
        }

        func word(_ zoneID: CKRecordZone.ID) -> String {
            switch zoneID.ownerName {
            case "": return "empty"
            case CKCurrentUserDefaultName: return "placeholder"
            case account: return "account"
            default: return "other"
            }
        }
    }

    func perform(_ command: SharingLabCommand) async throws -> [String: SharingLabValue] {
        guard let container = cloud() else { throw SharingLabError.refused("iCloud is not ready") }
        do {
            let chapter = try command.argument("chapter")
            guard chapter.hasPrefix(SharingLabGateProbe.zonePrefix) else { throw SharingLabError.refused("not a chapter of this probe") }
            let account = try await container.userRecordID().recordName
            guard !account.isEmpty, account != CKCurrentUserDefaultName else {
                throw SharingLabError.refused("iCloud does not say the account's ID")
            }
            let place = Place(database: container.privateCloudDatabase, chapter: chapter, gate: try command.argument("gate"), account: account)
            switch command.op {
            case "spellLook": return try await look(place)
            case "spellSend": return try await send(command, place)
            default: throw SharingLabError.unknownOperation(command.op)
            }
        } catch let error as CKError {
            // Only the code goes out, in the form the script reads.
            let retry = error.retryAfterSeconds.map { (seconds: Double) -> String in "; Retry after \(seconds) seconds" } ?? ""
            throw SharingLabError.refused("<CKError code: \"text left out\" (\(error.errorCode)/0)\(retry)>")
        }
    }

    /// The share and the person's record, both read in one way.
    private func pair(_ way: Way, _ place: Place) async throws -> (share: CKShare, record: CKRecord) {
        let zoneID = place.zone(way)
        var found: [String: CKRecord] = [:]
        if way.asksByRecord {
            for name in [CKRecordNameZoneWideShare, place.gate] {
                found[name] = try await place.database.record(for: CKRecord.ID(recordName: name, zoneID: zoneID))
            }
        } else {
            var token: CKServerChangeToken?
            while true {
                let page = try await place.database.recordZoneChanges(inZoneWith: zoneID, since: token)
                for (id, result) in page.modificationResultsByID { found[id.recordName] = try result.get().record }
                token = page.changeToken
                if !page.moreComing { break }
            }
        }
        guard let share = found[CKRecordNameZoneWideShare] as? CKShare, let record = found[place.gate] else {
            throw SharingLabError.notFound("the chapter's share or the person's record")
        }
        return (share, record)
    }

    /// Reads only. Each row is one way; `app` is the pair Moments would send:
    /// the share by its record ID, the record from the zone's changes and
    /// then kept as system fields, both asked for by the account's ID.
    private func look(_ place: Place) async throws -> [String: SharingLabValue] {
        var rows: [SharingLabValue] = []
        var app: (share: CKRecordZone.ID?, record: CKRecordZone.ID?)
        for way in Way.allCases {
            let pair = try await pair(way, place)
            let kept = try SharingLabGateProbe.unarchived(SharingLabGateProbe.archived(pair.record)).recordID.zoneID
            let share = pair.share.recordID.zoneID, record = pair.record.recordID.zoneID
            if way == .recordAccount { app.share = share }
            if way == .changesAccount { app.record = kept }
            rows.append(.object([
                "way": .string(way.rawValue), "share": .string(place.word(share)), "record": .string(place.word(record)),
                "kept": .string(place.word(kept)), "same": .bool(share == record && share == kept),
            ]))
        }
        guard let share = app.share, let record = app.record else { throw SharingLabError.notFound("the pair the app would send") }
        let zones = try await place.database.allRecordZones()
        let listed = zones.first { (zone: CKRecordZone) -> Bool in zone.zoneID.zoneName == place.chapter }
        return [
            "rows": .array(rows),
            "app": .object(["share": .string(place.word(share)), "record": .string(place.word(record)), "same": .bool(share == record)]),
            "listed": .optional(listed.map { (zone: CKRecordZone) -> String in place.word(zone.zoneID) }),
        ]
    }

    /// The share (a new title) and the person's record in one atomic request,
    /// each read in its own way. `stale` names the half that is changed
    /// behind its back first, so that iCloud must refuse it. Then what is there.
    private func send(_ command: SharingLabCommand, _ place: Place) async throws -> [String: SharingLabValue] {
        guard let shareWay = Way(rawValue: try command.argument("shareWay")), let recordWay = Way(rawValue: try command.argument("recordWay")) else {
            throw SharingLabError.refused("no such way to read")
        }
        let value = try command.argument("value")
        let stale = try command.argument("stale")
        let share = try await pair(shareWay, place).share
        let read = try await pair(recordWay, place).record
        let record = try SharingLabGateProbe.unarchived(SharingLabGateProbe.archived(read))
        let field = CKShare.SystemFieldKey.title
        switch stale {
        case "none": break
        case "share", "record":
            let newer = try await pair(.recordPlaceholder, place)
            let changed: CKRecord = stale == "share" ? newer.share : newer.record
            if stale == "share" {
                changed[field] = ("Synthetic chapter " + UUID().uuidString) as NSString
            } else {
                changed["name"] = "changed in between"
            }
            let first = await SharingLabGateProbe.send(SharingLabGateProbe.request(saving: [changed]), to: place.database)
            guard first.saved[changed.recordID.recordName] == 0 else { throw SharingLabError.refused("the change in between: \(first.whole)") }
        default: throw SharingLabError.refused("stale is share, record or none")
        }
        let title = "Synthetic chapter " + value
        share[field] = title as NSString
        record["name"] = value
        let same = share.recordID.zoneID == record.recordID.zoneID
        let sent = (share: place.word(share.recordID.zoneID), record: place.word(record.recordID.zoneID))
        let answer = await SharingLabGateProbe.send(SharingLabGateProbe.request(saving: [share, record]), to: place.database)
        var out: [String: SharingLabValue] = [
            "request": answer.value, "same": .bool(same),
            "sent": .object(["share": .string(sent.share), "record": .string(sent.record)]),
            "answered": .object(answer.records.reduce(into: [String: SharingLabValue]()) { (all: inout [String: SharingLabValue], one) in
                all[one.key == CKRecordNameZoneWideShare ? "share" : "record"] = .string(place.word(one.value.recordID.zoneID))
            }),
        ]
        do {
            let now = try await pair(.recordPlaceholder, place)
            out["shareChanged"] = .bool((now.share[field] as? String) == title)
            out["recordChanged"] = .bool((now.record["name"] as? String) == value)
        } catch {
            out["readCode"] = .int(SharingLabGateProbe.code(error))
        }
        return out
    }
}
#endif
