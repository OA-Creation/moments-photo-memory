import Foundation
@testable import MomentsCore

/// Synthetic records for the sync tests. No real names, places or dates.
enum SyncFixtures {
    static let ownerAccount = "_owner0000000000000000000000000001"
    static let partnerAccount = "_partner00000000000000000000000002"
    static let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    static func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }

    static func trip(_ id: String, name: String = "Synthetic trip", at seconds: Double = 0) -> SyncRecord {
        SyncRecord(type: .trip, id: id, fields: [
            "name": .string(name),
            "updatedAt": .date(at(seconds))
        ])
    }

    static func place(_ id: String, name: String, parent: String? = nil) -> SyncRecord {
        var record = SyncRecord(type: .place, id: id, fields: [
            "name": .string(name),
            "kindRaw": .string("spot"),
            "latitude": .double(0.01),
            "longitude": .double(0.02),
            "updatedAt": .date(t0)
        ])
        if let parent { record["parentID"] = .reference(parent) }
        return record
    }

    static func media(_ id: String, trip: String?, place: String? = nil, day: String = "2023-11-14") -> SyncRecord {
        var record = SyncRecord(type: .mediaItem, id: id, fields: [
            "captureDate": .date(t0),
            "kindRaw": .string("photo"),
            "width": .int(4000),
            "height": .int(3000),
            "isScreenshot": .bool(false),
            "localDayKey": .string(day),
            "updatedAt": .date(t0)
        ])
        if let trip { record["tripID"] = .reference(trip) }
        if let place { record["placeID"] = .reference(place) }
        return record
    }

    static func memory(_ id: String, media: String, text: String, author: String = SyncAccountMap.localAlias, at seconds: Double = 0) -> SyncRecord {
        SyncRecord(type: .memory, id: id, fields: [
            "mediaID": .reference(media),
            "text": .string(text),
            "authorAccountID": .string(author),
            "createdAt": .date(t0),
            "revision": .int(1),
            "updatedAt": .date(at(seconds)),
            "updatedBy": .string(author)
        ])
    }

    static func comment(_ id: String, memory: String, parent: String? = nil, text: String, author: String = SyncAccountMap.localAlias, at seconds: Double = 0) -> SyncRecord {
        var record = SyncRecord(type: .comment, id: id, fields: [
            "memoryID": .reference(memory),
            "text": .string(text),
            "authorAccountID": .string(author),
            "createdAt": .date(at(seconds)),
            "updatedAt": .date(at(seconds))
        ])
        if let parent { record["parentCommentID"] = .reference(parent) }
        return record
    }

    static func favorite(media: String, account: String = SyncAccountMap.localAlias, on: Bool, at seconds: Double = 0) -> SyncRecord {
        SyncRecord(type: .favorite, id: "\(media):\(account)", fields: [
            "mediaID": .reference(media),
            "accountID": .string(account),
            "isFavorite": .bool(on),
            "changedAt": .date(at(seconds))
        ])
    }

    static func tag(_ id: String, name: String) -> SyncRecord {
        SyncRecord(type: .tag, id: id, fields: [
            "normalizedName": .string(name.lowercased()),
            "displayName": .string(name),
            "updatedAt": .date(t0)
        ])
    }

    static func mediaTag(media: String, tag: String) -> SyncRecord {
        SyncRecord(type: .mediaTag, id: "\(media):\(tag)", fields: [
            "mediaID": .reference(media),
            "tagID": .reference(tag),
            "updatedAt": .date(t0)
        ])
    }

    static func group(_ id: String, name: String, owner: String = SyncAccountMap.localAlias) -> SyncRecord {
        SyncRecord(type: .userGroup, id: id, fields: [
            "name": .string(name),
            "kindRaw": .string("manual"),
            "ownerAccountID": .string(owner),
            "createdAt": .date(t0),
            "updatedAt": .date(t0)
        ])
    }

    static func groupItem(group: String, media: String, by account: String = SyncAccountMap.localAlias) -> SyncRecord {
        SyncRecord(type: .userGroupItem, id: "\(group):\(media)", fields: [
            "groupID": .reference(group),
            "mediaID": .reference(media),
            "addedBy": .string(account),
            "excluded": .bool(false),
            "addedAt": .date(t0)
        ])
    }

    /// A record as CloudKit hands it back: named by its record name, holding
    /// only schema fields and the Moments ID, with dates kept to the
    /// millisecond the way the server stores them.
    static func cloudShaped(_ record: SyncRecord, recordName: String) -> SyncRecord {
        var shaped = SyncRecord(type: record.type, id: recordName)
        for field in record.type.spec.fields {
            guard let value = record.fields[field.name] else { continue }
            if case .date(let date) = value {
                let milliseconds: Double = (date.timeIntervalSince1970 * 1000).rounded()
                shaped.fields[field.name] = .date(Date(timeIntervalSince1970: milliseconds / 1000))
            } else {
                shaped.fields[field.name] = value
            }
        }
        shaped.fields[SyncSchema.idField] = record.fields[SyncSchema.idField]
        return shaped
    }

    static func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-sync-tests-" + UUID().uuidString, isDirectory: true)
    }
}

/// One device: its local records, its sync state and its connection.
final class SimulatedDevice {
    let local: InMemorySyncLocalStore
    let coordinator: SyncCoordinator
    let driver: InMemorySyncDriver
    let folder: URL
    /// Whether the folder is this device's own temporary one, removed with it.
    private let ownsFolder: Bool

    /// `stateFolder` puts the sync state where a test laid it out (the
    /// app's `<account>/<role>` folder, say); by default a temporary folder.
    init(
        account: String,
        partner: String?,
        server: InMemorySyncServer,
        database: SyncDatabaseScope,
        records: [SyncRecord] = [],
        stateFolder: URL? = nil,
        space: SyncSpace = .shared,
        transport: @escaping (SyncRecord, String) -> SyncRecord = { (record: SyncRecord, _: String) -> SyncRecord in record }
    ) throws {
        let folder: URL = stateFolder ?? SyncFixtures.temporaryFolder()
        let state: SyncStateStore = try SyncStateStore(folder: folder)
        let local = InMemorySyncLocalStore(records)
        let accounts = SyncAccountMap(currentAccountID: account, partnerAccountID: partner)
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: database, space: space, local: local)
        self.folder = folder
        self.ownsFolder = stateFolder == nil
        self.local = local
        self.coordinator = coordinator
        self.driver = InMemorySyncDriver(coordinator: coordinator, server: server, transport: transport)
    }

    /// A local edit the app reports to the sync layer.
    func edit(_ record: SyncRecord) {
        local.write(record)
        coordinator.localRecordChanged(record.key)
    }

    func delete(_ key: SyncRecordKey) {
        local.remove(key)
        coordinator.localRecordDeleted(key)
    }

    func text(of memoryID: String) -> String? {
        local.record(for: SyncRecordKey(.memory, memoryID))?["text"]?.stringValue
    }

    deinit {
        if ownsFolder { try? FileManager.default.removeItem(at: folder) }
    }
}
