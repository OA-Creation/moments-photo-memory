// high-risk: sharing: the sharing lab's own sync engine, on made-up chapters only, to learn what it does with a list of zones
#if DEBUG
import CloudKit
import Foundation
import MomentsCore

/// A `CKSyncEngine` of its own that is told which zones to fetch, the way
/// the library's engines are (`nextFetchChangesOptions`), to learn what it
/// says of a zone that was deleted, named later, or does not exist
/// (`friend-engine`). It never sends, runs only when told
/// (`automaticallySync` off) and names only made-up chapters; of any other
/// zone only the number goes out. `scripts/sharing_lab_friend_next.py` judges.
@MainActor
struct SharingLabEngineProbe {
    static let operations: Set<String> = ["engineZone", "engineFetch", "engineDrop"]

    /// The app's own iCloud container; nil while signed out.
    let cloud: () -> CKContainer?

    /// By the script's label; CloudKit holds the delegate weakly.
    private static var running: [String: (engine: CKSyncEngine, listener: Listener)] = [:]
    /// Engine states as an app would find them on disk after a restart.
    private static var states: [String: Data] = [:]

    func perform(_ command: SharingLabCommand) async throws -> [String: SharingLabValue] {
        guard let container = cloud() else { throw SharingLabError.refused("iCloud is not ready") }
        defer { SharingLabRequestProbe.note(nil) }
        do {
            switch command.op {
            case "engineZone": return try await makeZone(command, in: container)
            case "engineFetch": return try await fetch(command, in: container)
            case "engineDrop":
                Self.running = [:]
                Self.states = [:]
                return [:]
            default: throw SharingLabError.unknownOperation(command.op)
            }
        } catch let error as CKError {
            // Only the code goes out, in the form the script reads.
            let retry = error.retryAfterSeconds.map { (seconds: Double) -> String in "; Retry after \(seconds) seconds" } ?? ""
            throw SharingLabError.refused("<CKError code: \"text left out\" (\(error.errorCode)/0)\(retry)>")
        }
    }

    /// Names a chapter of the owner; with `word` it is made, without it stays
    /// one that does not exist.
    private func makeZone(_ command: SharingLabCommand, in container: CKContainer) async throws -> [String: SharingLabValue] {
        let chapter = try command.argument("chapter")
        guard chapter.hasPrefix(SharingLabGateProbe.zonePrefix) else { throw SharingLabError.refused("not a chapter of this probe") }
        let zone = CKRecordZone(zoneName: chapter)
        if let name = command.args["word"] {
            let made = try await container.privateCloudDatabase.modifyRecordZones(saving: [zone], deleting: [])
            if case .failure(let error)? = made.saveResults[zone.zoneID] { throw error }
            let word = CKRecord(recordType: "Memory", recordID: CKRecord.ID(recordName: name, zoneID: zone.zoneID))
            word["text"] = "Synthetic words"
            let saved = await SharingLabGateProbe.send(SharingLabGateProbe.request(saving: [word]), to: container.privateCloudDatabase)
            guard saved.saved[name] == 0 else { throw SharingLabError.refused("the word was not saved: \(saved.whole)") }
        }
        SharingLabGateProbe.zones[chapter] = zone.zoneID
        return [:]
    }

    /// One `fetchChanges()`. `label` names the engine, `start` says which:
    /// `new` (no state), `on` (the running one) or `saved` (made from the
    /// state kept as `state`). `zones`: the chapters to name, by comma, or
    /// `all`. `keep`: a name to keep the state under afterwards.
    private func fetch(_ command: SharingLabCommand, in container: CKContainer) async throws -> [String: SharingLabValue] {
        let label = try command.argument("label")
        let start = try command.argument("start")
        let zones = try command.argument("zones")
        var scope = CKSyncEngine.FetchChangesOptions.Scope.all
        if zones != "all" {
            let named = try zones.split(separator: ",").map { (name: Substring) -> CKRecordZone.ID in
                guard let zoneID = SharingLabGateProbe.zones[String(name)] else { throw SharingLabError.notFound("a chapter to name") }
                return zoneID
            }
            // An empty list might be read as "everything".
            guard !named.isEmpty else { throw SharingLabError.refused("no zone named") }
            scope = .zoneIDs(named)
        }
        switch start {
        case "on": break
        case "new", "saved":
            var state: CKSyncEngine.State.Serialization?
            if start == "saved" {
                guard let data = Self.states[try command.argument("state")] else { throw SharingLabError.notFound("a kept state") }
                state = try JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
            }
            let database = try command.argument("database") == "shared" ? container.sharedCloudDatabase : container.privateCloudDatabase
            SharingLabRequestProbe.note("making a sync engine (\(start))")
            let listener = Listener(state: state)
            var configuration = CKSyncEngine.Configuration(database: database, stateSerialization: state, delegate: listener)
            configuration.automaticallySync = false
            Self.running[label] = (CKSyncEngine(configuration), listener)
        default: throw SharingLabError.refused("start is new, on or saved")
        }
        guard let (engine, listener) = Self.running[label] else { throw SharingLabError.notFound("a running engine") }
        listener.begin(scope)
        SharingLabRequestProbe.note("fetching with a sync engine (\(zones == "all" ? "all zones" : "named zones"))")
        let answer = await Self.fetched(by: engine)
        if let name = command.args["keep"] {
            guard let state = listener.state else { throw SharingLabError.notFound("the engine's state") }
            Self.states[name] = try JSONEncoder().encode(state)
        }
        return listener.report().merging(answer) { (_: SharingLabValue, one: SharingLabValue) -> SharingLabValue in one }
    }

    /// `code`: 0, the error's, or -2 when the engine did not come back within
    /// 100 s (it waits by itself while the network is away). `inner`: the
    /// codes inside a partial failure.
    private static func fetched(by engine: CKSyncEngine) async -> [String: SharingLabValue] {
        let once = Once()
        let work = Task.detached {
            do {
                try await CloudSyncEngine.outsideDelegateCallbacks { try await engine.fetchChanges() }
                once.finish(["code": .int(0), "inner": .array([])])
            } catch {
                let parts = (error as? CKError)?.partialErrorsByItemID ?? [:]
                let inner = parts.values.map { (one: any Error) -> Int in SharingLabGateProbe.code(one) }
                once.finish(["code": .int(SharingLabGateProbe.code(error)),
                             "inner": .array(Set(inner).sorted().map { (code: Int) -> SharingLabValue in .int(code) })])
            }
        }
        let watch = Task.detached {
            try? await Task.sleep(for: .seconds(100))
            once.finish(["code": .int(-2), "inner": .array([])])
        }
        let answer = await once.value()
        watch.cancel()
        work.cancel()
        return answer
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var answer: [String: SharingLabValue]?
        private var waiting: CheckedContinuation<[String: SharingLabValue], Never>?

        func finish(_ value: [String: SharingLabValue]) {
            lock.lock()
            guard answer == nil else { return lock.unlock() }
            answer = value
            let waiting = self.waiting
            self.waiting = nil
            lock.unlock()
            waiting?.resume(returning: value)
        }

        func value() async -> [String: SharingLabValue] {
            await withCheckedContinuation { (continuation: CheckedContinuation<[String: SharingLabValue], Never>) in
                lock.lock()
                if let answer {
                    lock.unlock()
                    continuation.resume(returning: answer)
                } else {
                    waiting = continuation
                    lock.unlock()
                }
            }
        }
    }

    /// What the engine said during one fetch.
    private final class Listener: CKSyncEngineDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var scope = CKSyncEngine.FetchChangesOptions.Scope.all
        private var latest: CKSyncEngine.State.Serialization?
        private var deleted: [String: String] = [:]
        private var changed: Set<String> = []
        private var records: [String: Set<String>] = [:]
        private var zoneCodes: [String: Int] = [:]
        private var others: Set<String> = []

        init(state: CKSyncEngine.State.Serialization?) { latest = state }

        var state: CKSyncEngine.State.Serialization? { lock.withLock { latest } }

        func begin(_ scope: CKSyncEngine.FetchChangesOptions.Scope) {
            lock.withLock {
                self.scope = scope
                deleted = [:]
                changed = []
                records = [:]
                zoneCodes = [:]
                others = []
            }
        }

        func report() -> [String: SharingLabValue] {
            lock.withLock {
                [
                    "deleted": .object(deleted.mapValues { (reason: String) -> SharingLabValue in .string(reason) }),
                    "changed": .array(changed.sorted().map { (name: String) -> SharingLabValue in .string(name) }),
                    "records": .object(records.mapValues { (names: Set<String>) -> SharingLabValue in
                        .array(names.sorted().map { (name: String) -> SharingLabValue in .string(name) })
                    }),
                    "zoneCodes": .object(zoneCodes.mapValues { (code: Int) -> SharingLabValue in .int(code) }),
                    "others": .int(others.count),
                ]
            }
        }

        /// Only under `lock`. Nil for a zone that is none of this probe's.
        private func own(_ zoneID: CKRecordZone.ID) -> String? {
            if zoneID.zoneName.hasPrefix(SharingLabGateProbe.zonePrefix) { return zoneID.zoneName }
            others.insert(zoneID.zoneName)
            return nil
        }

        func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
            lock.withLock { note(event) }
        }

        private func note(_ event: CKSyncEngine.Event) {
            switch event {
            case .stateUpdate(let update):
                latest = update.stateSerialization
            case .fetchedDatabaseChanges(let changes):
                for one in changes.modifications {
                    if let name = own(one.zoneID) { changed.insert(name) }
                }
                for one in changes.deletions {
                    guard let name = own(one.zoneID) else { continue }
                    switch one.reason {
                    case .deleted: deleted[name] = "deleted"
                    case .purged: deleted[name] = "purged"
                    case .encryptedDataReset: deleted[name] = "encryptedDataReset"
                    @unknown default: deleted[name] = "unknown"
                    }
                }
            case .fetchedRecordZoneChanges(let changes):
                for one in changes.modifications {
                    if let name = own(one.record.recordID.zoneID) { records[name, default: []].insert(one.record.recordID.recordName) }
                }
            case .didFetchRecordZoneChanges(let zone):
                if let name = own(zone.zoneID) { zoneCodes[name] = zone.error?.errorCode ?? 0 }
            default:
                break
            }
        }

        func nextFetchChangesOptions(
            _ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine
        ) async -> CKSyncEngine.FetchChangesOptions {
            var options = context.options
            options.scope = lock.withLock { scope }
            return options
        }

        /// Never sends anything.
        func nextRecordZoneChangeBatch(
            _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
        ) async -> CKSyncEngine.RecordZoneChangeBatch? { nil }
    }
}
#endif
