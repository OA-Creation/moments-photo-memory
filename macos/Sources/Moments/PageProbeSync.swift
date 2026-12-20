#if DEBUG
import CloudKit
import Darwin
import Foundation
import MomentsCore
import SwiftData

/// The page probe's stand-in for sharing ("sharing on" phases): after each
/// save it does what `CloudSyncEngine.reconcile` and a send do, on a context
/// of its own, off the main thread: read the library as sync records, work
/// out the shared set, queue the differences, then send them to an
/// `InMemorySyncServer` with every record built as the app's `CKRecord` and
/// read back. No iCloud, no network, no previews (the synthetic library has
/// no originals to make them from). Each pass reports its time, its CPU
/// time and how the app's memory moved (which includes the stand-in
/// server's copy of every record sent, which the real app does not keep).
actor PageProbeSync {
    struct Pass: Sendable {
        let seconds: Double
        let cpuSeconds: Double
        let records: Int
        let shared: Int
        let sent: Int
        /// Where the time went: reading the library as records, working
        /// out the shared set, comparing with the server's copy, and the
        /// send (with the fetch before it).
        let readSeconds: Double
        let scopeSeconds: Double
        let compareSeconds: Double
        let sendSeconds: Double
        /// Whether the library was read whole, and how many rows were read
        /// again otherwise.
        let readWhole: Bool
        let rowsReread: Int
        let footprintBefore: UInt64
        let footprintAfter: UInt64
    }

    /// The sync's own context, so its saves do not set off another pass.
    nonisolated let contextID: ObjectIdentifier
    private let context: ModelContext
    private let store: SwiftDataSyncStore
    private let coordinator: SyncCoordinator
    private let driver: InMemorySyncDriver
    private let scope: SharingScope

    init(container: ModelContainer, folder: URL, scope: SharingScope) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        // The wire name of this Mac's person; locally they stay `local-me`.
        let accounts = SyncAccountMap(currentAccountID: "probe-me", partnerAccountID: "probe-partner")
        let state = try SyncStateStore(folder: folder)
        let store = SwiftDataSyncStore(
            context: context,
            accounts: accounts,
            orphans: SyncOrphanLinks(file: folder.appending(path: "orphans.json"))
        )
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, local: store)
        let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let transport: (SyncRecord, String) -> SyncRecord = { (record: SyncRecord, name: String) -> SyncRecord in
            let ckRecord: CKRecord = CloudKitRecordCoding.ckRecord(
                from: record, recordName: name, zoneID: zone, systemFields: nil,
                assetFile: { (_: SyncAssetRef) -> URL? in nil }
            )
            return CloudKitRecordCoding.syncRecord(from: ckRecord, storeAsset: { (_: URL) -> SyncAssetRef? in nil }) ?? record
        }
        self.context = context
        self.contextID = ObjectIdentifier(context)
        self.store = store
        self.coordinator = coordinator
        self.driver = InMemorySyncDriver(coordinator: coordinator, server: InMemorySyncServer(), transport: transport)
        self.scope = scope
    }

    /// One reconcile and send, as after a save. `changes` are the synced
    /// rows saved since the last pass, as `SharingController` hands them to
    /// `CloudSyncEngine.reconcile`.
    func pass(changes: SyncLocalChanges) -> Pass {
        let started: Double = ProcessInfo.processInfo.systemUptime
        let cpuStarted: UInt64 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let before: UInt64 = Self.footprint()
        let wholeBefore: Int = store.snapshot.wholeReads
        let rowsBefore: Int = store.snapshot.rowsReread
        store.noteLocalChanges(changes)
        var records: [SyncRecord] = (try? store.allRecords()) ?? []
        if coordinator.putBackMoves(in: records) {
            try? store.save()
            records = (try? store.allRecords()) ?? []
        }
        let read: Double = ProcessInfo.processInfo.systemUptime
        let keys: Set<SyncRecordKey> = SharingScopeResolver.includedKeys(scope: scope, records: records)
        var scoped = read
        store.reconcileSharedSnapshot(keys, records: records, scope: scope, coordinator: coordinator) {
            scoped = ProcessInfo.processInfo.systemUptime
        }
        try? store.save()
        try? coordinator.flush()
        let compared: Double = ProcessInfo.processInfo.systemUptime
        let queued: Int = coordinator.pending.count
        driver.sync()
        // One send stops after 50 batches; the app keeps sending until the
        // queue is empty, so a first sync of a large share leaves no backlog
        // for the next pass to time.
        var rounds = 0
        while !coordinator.pending.isEmpty, rounds < 100 {
            let before: Int = coordinator.pending.count
            _ = driver.send()
            rounds += 1
            if coordinator.pending.count >= before { break }
        }
        try? coordinator.flush()
        let sent: Int = queued - coordinator.pending.count
        let cpu: UInt64 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStarted
        return Pass(
            seconds: ProcessInfo.processInfo.systemUptime - started,
            cpuSeconds: Double(cpu) / 1_000_000_000,
            records: records.count,
            shared: keys.count,
            sent: sent,
            readSeconds: read - started,
            scopeSeconds: scoped - read,
            compareSeconds: compared - scoped,
            sendSeconds: ProcessInfo.processInfo.systemUptime - compared,
            readWhole: store.snapshot.wholeReads > wholeBefore,
            rowsReread: store.snapshot.rowsReread - rowsBefore,
            footprintBefore: before,
            footprintAfter: Self.footprint()
        )
    }

    nonisolated private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
#endif
