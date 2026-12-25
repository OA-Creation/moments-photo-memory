// high-risk: sharing: the stand-in CloudKit zone the sync tests and the synthetic library run against
import Foundation

/// A stand-in for one CloudKit zone, for tests and for the app's synthetic
/// UI-test mode. It keeps CloudKit's rules that matter to the merge logic:
/// a save must quote the change tag it last saw (`serverRecordChanged`
/// otherwise), saving a record the zone deleted fails (`unknownItem`), and
/// fetches return what changed since a token, and a zone whose owner is out
/// of iCloud storage refuses saves (`quotaExceeded`) but still takes deletes.
public final class InMemorySyncServer {
    public enum SaveResult: Equatable {
        case saved(SyncRecord, systemFields: Data)
        case conflict(SyncRecord, systemFields: Data)
        case gone
        case storageFull
    }

    public enum Change: Equatable {
        case saved(SyncRecord, recordName: String, systemFields: Data)
        case deleted(SyncRecordType, recordName: String)
    }

    private struct Stored {
        var record: SyncRecord
        var tag: Int
    }

    /// One device's entry in the zone's device list
    /// (``SyncSchema/deviceRecordType``), as a fetch hands it over.
    public struct DeviceEntry: Equatable {
        public var recordName: String
        public var fields: [String: SyncValue]
        public var systemFields: Data
        /// When the server saved it.
        public var modifiedAt: Date
    }

    public enum DeviceSaveResult: Equatable {
        case saved(systemFields: Data)
        case conflict(systemFields: Data)
        case storageFull
    }

    private var stored: [String: Stored] = [:]
    private var deleted = Set<String>()
    /// The device list, by record name, with the sequence of its last save.
    private var devices: [String: (entry: DeviceEntry, tag: Int, sequence: Int)] = [:]
    private var log: [(sequence: Int, change: Change)] = []
    private var sequence = 0
    private var nextTag = 1
    /// While false, every call behaves like a device without a network.
    public var isReachable = true
    /// While true, the zone owner's iCloud storage is full: saves are
    /// refused, deletes still go through.
    public var isStorageFull = false

    /// Whether a save that does not name ``SyncSchema/restsOnField`` leaves it
    /// as it was. Nobody has seen yet which of the two CloudKit does.
    public var keepsUnnamedMarks = false

    public init() {}

    public var recordCount: Int { stored.count }

    /// The token a fetch of every change so far ends at.
    public var latestToken: Int { sequence }

    /// The records of one type the zone holds.
    public func records(of type: SyncRecordType) -> [SyncRecord] {
        stored.values.map(\.record).filter { $0.type == type }
    }

    public func record(type: SyncRecordType, recordName: String) -> SyncRecord? {
        stored[Self.slot(type, recordName)]?.record
    }

    func read(_ name: String) -> (record: SyncRecord, fields: Data)? {
        stored[name].map { ($0.record, Self.systemFields($0.tag)) }
    }

    public func save(_ record: SyncRecord, recordName: String, systemFields: Data?) -> SaveResult? {
        guard isReachable else { return nil }
        guard !isStorageFull else { return .storageFull }
        let slot = Self.slot(record.type, recordName)
        var record = record
        if keepsUnnamedMarks, record.fields[SyncSchema.restsOnField] == nil { record.fields[SyncSchema.restsOnField] = stored[slot]?.record.fields[SyncSchema.restsOnField] }
        if let current = stored[slot] {
            guard let systemFields, Self.tag(from: systemFields) == current.tag else {
                return .conflict(current.record, systemFields: Self.systemFields(current.tag))
            }
        } else if deleted.contains(slot), systemFields != nil {
            return .gone
        }
        let tag = nextTag
        nextTag += 1
        stored[slot] = Stored(record: record, tag: tag)
        deleted.remove(slot)
        let fields = Self.systemFields(tag)
        append(.saved(record, recordName: recordName, systemFields: fields))
        return .saved(record, systemFields: fields)
    }

    @discardableResult
    public func delete(_ type: SyncRecordType, recordName: String) -> Bool {
        guard isReachable else { return false }
        let slot = Self.slot(type, recordName)
        stored[slot] = nil
        deleted.insert(slot)
        append(.deleted(type, recordName: recordName))
        return true
    }

    /// Saves one device's entry, quoting the change tag it last saw like any
    /// record. `now` is the server's clock.
    public func saveDevice(_ registration: SyncDeviceRegistration, systemFields: Data?, now: Date) -> DeviceSaveResult? {
        guard isReachable else { return nil }
        guard !isStorageFull else { return .storageFull }
        let name = registration.recordName
        if let current = devices[name], systemFields.flatMap(Self.tag(from:)) != current.tag {
            return .conflict(systemFields: Self.systemFields(current.tag))
        }
        let tag = nextTag
        nextTag += 1
        sequence += 1
        let fields = Self.systemFields(tag)
        let entry = DeviceEntry(recordName: name, fields: registration.fields, systemFields: fields, modifiedAt: now)
        devices[name] = (entry, tag, sequence)
        return .saved(systemFields: fields)
    }

    /// The device entries saved after `token` (every entry from 0).
    public func deviceEntries(since token: Int) -> [DeviceEntry]? {
        guard isReachable else { return nil }
        return devices.values.filter { $0.sequence > token }.sorted { $0.sequence < $1.sequence }.map(\.entry)
    }

    /// The zone's device list (tests).
    public var deviceRecordNames: [String] { devices.keys.sorted() }

    /// Changes after `token`, each record's latest state once, and the new
    /// token. With a `limit`, only the first changes, and a token that picks
    /// up after them, as a fetch that stopped partway.
    public func changes(since token: Int, limit: Int? = nil) -> (changes: [Change], token: Int)? {
        guard isReachable else { return nil }
        var latest: [String: (Int, Change)] = [:]
        for entry in log where entry.sequence > token {
            let slot: String
            switch entry.change {
            case .saved(let record, let name, _): slot = Self.slot(record.type, name)
            case .deleted(let type, let name): slot = Self.slot(type, name)
            }
            latest[slot] = (entry.sequence, entry.change)
        }
        let ordered = latest.values.sorted { $0.0 < $1.0 }
        if let limit, ordered.count > limit {
            let part = ordered.prefix(max(0, limit))
            return (part.map { $0.1 }, part.last?.0 ?? token)
        }
        return (ordered.map { $0.1 }, sequence)
    }

    private func append(_ change: Change) {
        sequence += 1
        log.append((sequence, change))
    }

    /// Like CloudKit, a record name is unique in the zone whatever its type.
    private static func slot(_ type: SyncRecordType, _ name: String) -> String {
        name
    }

    private static func systemFields(_ tag: Int) -> Data {
        Data(String(tag).utf8)
    }

    private static func tag(from data: Data) -> Int? {
        Int(String(decoding: data, as: UTF8.self))
    }
}

/// Runs one device's send and fetch against an ``InMemorySyncServer`` the
/// way the app's `CKSyncEngine` delegate does against CloudKit. With the
/// coordinator's ``SyncCoordinator/formats`` set, it keeps the device list
/// the way the app does (``SyncDeviceRegistry``).
public final class InMemorySyncDriver {
    public let coordinator: SyncCoordinator
    public let server: InMemorySyncServer
    /// Where fetches have got to: the engine's change token, which the app
    /// saves with the engine's state.
    public private(set) var token: Int
    /// New words from the other person seen by the last ``fetch()``, as
    /// the app would announce them.
    public private(set) var lastArrivals: [SyncArrival] = []
    /// Sending held back after the zone's storage filled up, as the app's
    /// engine does.
    public private(set) var storageHold = SyncStorageHold()
    /// What a record looks like after the trip to the server and back, given
    /// its record name. Tests on the Mac pass the CloudKit encoding here, so
    /// every save and fetch goes through a real `CKRecord`.
    private let transport: (SyncRecord, String) -> SyncRecord
    /// What this device reads of a record the server hands it (a fetch, a
    /// save's result, a conflict), given its record name. Tests pass a
    /// filter here to stand in for an older app version that does not know
    /// every field.
    private let receive: (SyncRecord, String) -> SyncRecord

    /// `token` picks up where an earlier launch's fetches got to.
    public init(
        coordinator: SyncCoordinator,
        server: InMemorySyncServer,
        token: Int = 0,
        transport: @escaping (SyncRecord, String) -> SyncRecord = { (record: SyncRecord, _: String) -> SyncRecord in record },
        receive: @escaping (SyncRecord, String) -> SyncRecord = { (record: SyncRecord, _: String) -> SyncRecord in record }
    ) {
        self.coordinator = coordinator
        self.server = server
        self.token = token
        self.transport = transport
        self.receive = receive
    }

    /// Sends until the queue is empty, the server is unreachable or its
    /// storage is full. While ``storageHold`` holds, nothing is sent. Returns
    /// the merges that happened. This device's entry in the device list
    /// goes first, when it is due.
    @discardableResult
    public func send(now: Date = Date()) -> [SyncMergeResult] {
        var merges: [SyncMergeResult] = []
        var rounds = 0
        defer {
            // Nothing is left to send: nothing waits for space.
            if coordinator.pending.isEmpty { storageHold.saved() }
        }
        guard sendRegistration(now: now) else { return merges }
        if server.isReachable {
            for read in coordinator.unresolvedExitReads() {
                let current = server.read(read.recordName)
                coordinator.verifiedExit(read, record: current.map { receive($0.record, read.recordName) },
                                         systemFields: current?.fields)
            }
        }
        coordinator.librarySaved()
        while !coordinator.pending.isEmpty && rounds < 50 && !storageHold.holds(now: now) {
            rounds += 1
            let batch = coordinator.outgoingBatch(now: now)
            if batch.isEmpty { break }
            // As in the app: room again only when a save went through and
            // none of the batch was refused for space.
            var saved = false
            var refused = false
            defer { if saved && !refused { storageHold.saved() } }
            for outgoing in batch {
                switch outgoing {
                case .save(let record, let name, let fields, let change):
                    switch server.save(transport(record, name), recordName: name, systemFields: fields) {
                    case .saved(let stored, let systemFields)?:
                        saved = true
                        coordinator.didSave(change, serverRecord: receive(stored, name), recordName: name, systemFields: systemFields)
                    case .conflict(let current, let systemFields)?:
                        if let merge = coordinator.saveConflicted(change, serverRecord: receive(current, name), recordName: name, systemFields: systemFields) {
                            merges.append(merge)
                        }
                    case .gone?:
                        coordinator.saveFailedBecauseRecordIsGone(change)
                    case .storageFull?:
                        // The change stays queued; the rest of the batch is
                        // refused the same way.
                        storageHold.refused(now: now)
                        refused = true
                    case nil:
                        return merges
                    }
                case .delete(let type, let name, let change):
                    guard server.delete(type, recordName: name) else { return merges }
                    coordinator.didDelete(change)
                }
            }
        }
        return merges
    }

    /// Saves this device's entry in the device list when it is due. False
    /// when the server cannot be reached.
    private func sendRegistration(now: Date) -> Bool {
        guard let formats = coordinator.formats, !storageHold.holds(now: now) else { return true }
        // A second try after a conflict, quoting the server's copy.
        for _ in 0..<2 {
            guard let due = formats.registrationToSend(now: now) else { return true }
            switch server.saveDevice(due.entry, systemFields: due.systemFields, now: now) {
            case .saved(let systemFields)?:
                formats.didSendRegistration(due.entry, systemFields: systemFields)
                return true
            case .conflict(let systemFields)?:
                formats.registrationConflicted(serverSystemFields: systemFields)
            case .storageFull?:
                storageHold.refused(now: now)
                return true
            case nil:
                return false
            }
        }
        return true
    }

    /// Fetches what changed since the last fetch. With a `limit`, stops
    /// after that many changes, as a fetch the app quit in the middle of:
    /// the zone is then not all here (``SyncCoordinator/zoneIsComplete``).
    ///
    /// With ``SyncCoordinator/formats`` set, device entries go to the
    /// registry, and a record in a format this build cannot read is refused
    /// by the coordinator; the token moves past it all the same, the worst
    /// the engine may do. When the registry asks, the zone is first read
    /// apart from the token, as the app reads it directly: every record
    /// again after records were refused, or the whole device list.
    @discardableResult
    public func fetch(limit: Int? = nil) -> [SyncMergeResult] {
        lastArrivals = []
        var merges: [SyncMergeResult] = []
        let formats: SyncDeviceRegistry? = coordinator.formats
        if let formats, token > 0, formats.needsRefetch || formats.needsDeviceList {
            guard let entries = server.deviceEntries(since: 0) else { return [] }
            if formats.needsRefetch {
                guard let all = server.changes(since: 0) else { return [] }
                take(entries, into: formats)
                // As from CloudKit, a read from the start brings what the
                // zone holds, and no deletions.
                merges += apply(all.changes.filter { (change: InMemorySyncServer.Change) -> Bool in
                    if case .saved = change { return true }
                    return false
                })
                formats.fetchFromStartCompleted()
            } else {
                take(entries, into: formats)
                formats.deviceListFetched()
            }
        }
        if token > 0, limit == nil, coordinator.needsMarks, let all = server.changes(since: 0) {
            for case .saved(let stored, let name, _) in all.changes { coordinator.noteMark(receive(stored, name)) }
            coordinator.wholeOwnZoneWasRead()
        }
        let fromStart: Bool = token == 0
        guard let result = server.changes(since: token, limit: limit) else { return merges }
        if let formats {
            guard let entries = server.deviceEntries(since: token) else { return merges }
            take(entries, into: formats)
        }
        merges += apply(result.changes)
        token = result.token
        let complete: Bool = result.token == server.latestToken
        coordinator.zoneIsComplete = complete
        if complete { coordinator.noteCompletedRead() }
        // A first fetch that stopped partway goes on from its token: the
        // read apart from the token then brings the device list.
        if complete {
            if fromStart { coordinator.wholeOwnZoneWasRead() }
            if fromStart { formats?.fetchFromStartCompleted() } else { formats?.fetchCompleted() }
        }
        return merges
    }

    private func take(_ entries: [InMemorySyncServer.DeviceEntry], into formats: SyncDeviceRegistry) {
        for entry in entries {
            formats.fetchedDevice(recordName: entry.recordName, fields: entry.fields, systemFields: entry.systemFields, modifiedAt: entry.modifiedAt)
        }
    }

    private func apply(_ changes: [InMemorySyncServer.Change]) -> [SyncMergeResult] {
        var merges: [SyncMergeResult] = []
        for change in changes {
            switch change {
            case .saved(let stored, let name, let fields):
                let record: SyncRecord = receive(stored, name)
                if let arrival = coordinator.arrival(of: record) { lastArrivals.append(arrival) }
                if let merge = coordinator.fetched(record, recordName: name, systemFields: fields) {
                    merges.append(merge)
                }
            case .deleted(let type, let name):
                coordinator.fetchedDeletion(type: type, recordName: name)
            }
        }
        return merges
    }

    /// Fetch, then send, as the engine does after a push or on launch.
    @discardableResult
    public func sync(now: Date = Date()) -> [SyncMergeResult] {
        fetch() + send(now: now)
    }

    /// Send on the next pass without waiting out the storage hold (Sync now,
    /// or a launch).
    public func tryNow() {
        storageHold.tryNow()
    }
}
