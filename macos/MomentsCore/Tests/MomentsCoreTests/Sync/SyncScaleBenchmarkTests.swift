import Foundation
import XCTest
@testable import MomentsCore
#if canImport(Darwin)
import Darwin
#endif

/// Scale benchmark for Step 1 (`MomentsCore/Sync` storage, cold-shard LRU,
/// `names/` 256-shard writes, `pending.json` throttling, and bucketed reconcile).
///
/// Runs with 2,000 items by default in CI. For the 50,000-item benchmark:
///
///     MOMENTS_SYNC_SCALE_BENCH=50000 swift test -c release -Xswiftc -DDEBUG --filter SyncScaleBenchmarkTests
///
/// (`-Xswiftc -DDEBUG` is needed while `TestDataIsolationGuardTests` uses `#if DEBUG`.)
/// Each printed metric line starts with `SYNCSCALE`.
final class SyncScaleBenchmarkTests: XCTestCase {
    private var itemCount: Int {
        Int(ProcessInfo.processInfo.environment["MOMENTS_SYNC_SCALE_BENCH"] ?? "") ?? 2_000
    }

    private let accounts = SyncAccountMap(
        currentAccountID: SyncFixtures.ownerAccount,
        partnerAccountID: SyncFixtures.partnerAccount
    )
    private let hmacKey = Data(repeating: 0x3C, count: 32)
    /// Realistic archived CKRecord system-fields payload (~640 B).
    private let sampleSystemFields = Data(repeating: 0x42, count: 640)

    private struct RunMetrics {
        var uploadSeconds: Double
        var bulkNamesBytes: Int
        var bulkPendingBytes: Int
        var pendingFlushWrites: Int
        var incrementalNamesBytes: Int
        var coldLaunchSeconds: Double
        var warmReconcileSeconds: Double
        var residentShardsAfterAllBaseKeys: Int
        var residentShardsAfterReconcile: Int
        var residentShardsAfterEvict: Int
        var warmReconcileDiskLoads: Int
        var coldReopenRSSDeltaMB: Double?
    }

    func testSyncScaleOffVsOnBenchmark() throws {
        let count = itemCount
        let records = makeOwnZoneRecords(totalItems: count)
        report("setup", "\(records.count) ok-* items (batch=300)")

        let off = try runScenario(records: records, scaleEnabled: false)
        let on = try runScenario(records: records, scaleEnabled: true)

        let offBulkTotal = off.bulkNamesBytes + off.bulkPendingBytes
        let onBulkTotal = on.bulkNamesBytes + on.bulkPendingBytes
        let bulkTotalReduction = Double(offBulkTotal - onBulkTotal) / Double(max(1, offBulkTotal))
        let pendingBytesReduction = Double(off.bulkPendingBytes - on.bulkPendingBytes) / Double(max(1, off.bulkPendingBytes))
        let incrementalNamesReduction = Double(off.incrementalNamesBytes - on.incrementalNamesBytes) / Double(max(1, off.incrementalNamesBytes))

        report("bulk-write-bytes", String(
            format: "OFF=%.2f MB (names=%.2f, pending=%.2f) vs ON=%.2f MB (names=%.2f, pending=%.2f), totalReduction=%.1f%%, pendingReduction=%.1f%%",
            mb(offBulkTotal), mb(off.bulkNamesBytes), mb(off.bulkPendingBytes),
            mb(onBulkTotal), mb(on.bulkNamesBytes), mb(on.bulkPendingBytes),
            bulkTotalReduction * 100, pendingBytesReduction * 100
        ))
        report("incremental-names-bytes", String(
            format: "50x10 edits: OFF=%.2f MB vs ON=%.2f MB, reduction=%.1f%%",
            mb(off.incrementalNamesBytes), mb(on.incrementalNamesBytes), incrementalNamesReduction * 100
        ))
        report("pending-writes", "OFF=\(off.pendingFlushWrites) vs ON=\(on.pendingFlushWrites)")
        report("upload-time", String(format: "OFF=%.3fs vs ON=%.3fs", off.uploadSeconds, on.uploadSeconds))
        report("cold-launch-time", String(
            format: "allBaseKeys+reconcile: OFF=%.3fs vs ON=%.3fs (ON residentAfterAllKeys=%d, residentAfterReconcile=%d, afterEvict=%d)",
            off.coldLaunchSeconds, on.coldLaunchSeconds,
            on.residentShardsAfterAllBaseKeys, on.residentShardsAfterReconcile, on.residentShardsAfterEvict
        ))
        report("warm-reconcile-time", String(
            format: "2nd steady-state pass: OFF=%.3fs vs ON=%.3fs (ON warmDiskLoads=%d)",
            off.warmReconcileSeconds, on.warmReconcileSeconds, on.warmReconcileDiskLoads
        ))
        if let offRSS = off.coldReopenRSSDeltaMB, let onRSS = on.coldReopenRSSDeltaMB {
            report("cold-reopen-rss-delta", String(format: "OFF=+%.1f MB vs ON=+%.1f MB", offRSS, onRSS))
        }

        // Core Step 1 invariants (verified at both 2,000 and 50,000 items).
        let minPendingReduction = count >= 10_000 ? 0.85 : 0.55
        XCTAssertGreaterThanOrEqual(pendingBytesReduction, minPendingReduction, "bulk pending.json write bytes must drop sharply")
        XCTAssertGreaterThanOrEqual(incrementalNamesReduction, 0.90, "sharded names/ must cut incremental write bytes >=90%")
        XCTAssertEqual(on.residentShardsAfterAllBaseKeys, 0, "allBaseKeys() streaming index must retain 0 shards")
        XCTAssertLessThanOrEqual(on.residentShardsAfterReconcile, SyncStateStore.defaultMaxResidentShards)
        XCTAssertEqual(on.residentShardsAfterEvict, 0)
        XCTAssertEqual(on.warmReconcileDiskLoads, 0, "warm reconcile on unchanged records must load 0 shards")
        XCTAssertLessThanOrEqual(on.warmReconcileSeconds, max(off.warmReconcileSeconds * 1.15, off.warmReconcileSeconds + 0.015), "flag-on warm reconcile must not regress vs flag-off")
    }

    private func makeOwnZoneRecords(totalItems: Int) -> [SyncRecord] {
        var records: [SyncRecord] = []
        records.reserveCapacity(totalItems)
        let tripID = "bench-trip-0"
        records.append(SyncFixtures.trip(tripID, name: "Synthetic Benchmark Trip"))
        let remaining = max(0, totalItems - 1)
        let mediaCount = (remaining * 2) / 3
        let memoryCount = remaining - mediaCount
        for i in 0..<mediaCount {
            let mediaID = "bench-m-\(i)"
            records.append(SyncFixtures.media(mediaID, trip: tripID, day: "2024-05-\(String(format: "%02d", (i % 28) + 1))"))
        }
        for i in 0..<memoryCount {
            let mediaID = "bench-m-\(i % max(1, mediaCount))"
            records.append(SyncFixtures.memory("bench-mem-\(i)", media: mediaID, text: "Synthetic benchmark note \(i)"))
        }
        return records
    }

    private func runScenario(records: [SyncRecord], scaleEnabled: Bool) throws -> RunMetrics {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        var uploadSeconds = 0.0
        var bulkNamesBytes = 0
        var bulkPendingBytes = 0
        var pendingFlushWrites = 0
        var incrementalNamesBytes = 0
        var clock = SyncFixtures.t0

        // Phase 1 & 2 inside inner scope so temporary stores release before cold reopen RSS measurement.
        try {
            let local = InMemorySyncLocalStore(records)
            let state = try SyncStateStore(folder: folder, scaleEnabled: scaleEnabled)
            let coord = SyncCoordinator(
                accounts: accounts,
                state: state,
                database: .privateDatabase,
                space: .own,
                local: local,
                recordNameBuilder: { [hmacKey] type, wireID in OwnZoneRecordName.make(type: type, wireID: wireID, key: hmacKey) },
                scaleEnabled: scaleEnabled,
                now: { clock }
            )

            // Phase 1: Initial batched upload (300 records per batch, matching CloudSyncEngine.defaultSendBatchLimit).
            let uploadStart = Date()
            coord.reconcile(localRecords: records)
            try coord.flush()
            while !coord.pending.isEmpty {
                let batch = coord.outgoingBatch(limit: 300)
                for item in batch {
                    if case .save(let wire, let name, _, let change) = item {
                        coord.didSave(change, serverRecord: wire, recordName: name, systemFields: sampleSystemFields, recordChangeTag: "etag-\(change.sequence)")
                    }
                }
                clock = clock.addingTimeInterval(0.01)
                try coord.flush()
            }
            uploadSeconds = Date().timeIntervalSince(uploadStart)
            bulkNamesBytes = state.bytesWrittenToNames
            bulkPendingBytes = state.bytesWrittenToPending
            pendingFlushWrites = coord.pendingFlushWriteCount

            // Phase 2: Steady-state incremental writes (50 batches x 10 new ok-* records on populated library).
            let namesBeforeInc = state.bytesWrittenToNames
            for batchIdx in 0..<50 {
                for j in 0..<10 {
                    let rec = SyncFixtures.trip("inc-\(batchIdx)-\(j)")
                    let name = OwnZoneRecordName.make(type: .trip, wireID: rec.id, key: hmacKey)
                    state.setBase(rec, recordName: name, systemFields: sampleSystemFields, recordChangeTag: "inc-\(batchIdx)-\(j)")
                }
                try state.flushBases()
            }
            incrementalNamesBytes = state.bytesWrittenToNames - namesBeforeInc
            // Remove the 500 incremental trips so Phase 3 reconcile matches `records` cleanly.
            for batchIdx in 0..<50 {
                for j in 0..<10 {
                    state.removeBase(SyncRecordKey(.trip, "inc-\(batchIdx)-\(j)"))
                }
            }
            try state.flushBases()
        }()

        // Phase 3: Cold reopen -> cold launch (allBaseKeys + 1st reconcile) -> warm 2nd reconcile -> evictCleanShards().
        let local = InMemorySyncLocalStore(records)
        let rssBefore = residentMegabytes()
        let coldState = try SyncStateStore(folder: folder, scaleEnabled: scaleEnabled)
        let coldCoord = SyncCoordinator(
            accounts: accounts,
            state: coldState,
            database: .privateDatabase,
            space: .own,
            local: local,
            recordNameBuilder: { [hmacKey] type, wireID in OwnZoneRecordName.make(type: type, wireID: wireID, key: hmacKey) },
            scaleEnabled: scaleEnabled,
            now: { clock }
        )
        let coldStart = Date()
        let allKeys = coldState.allBaseKeys()
        XCTAssertEqual(allKeys.count, records.count)
        let residentAfterKeys = coldState.residentBaseShardCount
        coldCoord.reconcile(localRecords: records)
        let coldLaunchSeconds = Date().timeIntervalSince(coldStart)
        let residentAfterReconcile = coldState.residentBaseShardCount
        XCTAssertTrue(coldCoord.pending.isEmpty)

        // Warm 2nd steady-state reconcile pass (best of 3 to smooth jitter).
        let loadsBeforeWarm = coldState.baseShardDiskLoads
        var warmReconcileSeconds = Double.infinity
        for _ in 0..<3 {
            let start = Date()
            coldCoord.reconcile(localRecords: records)
            warmReconcileSeconds = min(warmReconcileSeconds, Date().timeIntervalSince(start))
        }
        let warmReconcileLoads = coldState.baseShardDiskLoads - loadsBeforeWarm
        XCTAssertTrue(coldCoord.pending.isEmpty)

        let rssAfter = residentMegabytes()
        let rssDelta = (rssBefore != nil && rssAfter != nil) ? (rssAfter! - rssBefore!) : nil

        coldState.evictCleanShards()
        let residentAfterEvict = coldState.residentBaseShardCount

        return RunMetrics(
            uploadSeconds: uploadSeconds,
            bulkNamesBytes: bulkNamesBytes,
            bulkPendingBytes: bulkPendingBytes,
            pendingFlushWrites: pendingFlushWrites,
            incrementalNamesBytes: incrementalNamesBytes,
            coldLaunchSeconds: coldLaunchSeconds,
            warmReconcileSeconds: warmReconcileSeconds,
            residentShardsAfterAllBaseKeys: residentAfterKeys,
            residentShardsAfterReconcile: residentAfterReconcile,
            residentShardsAfterEvict: residentAfterEvict,
            warmReconcileDiskLoads: warmReconcileLoads,
            coldReopenRSSDeltaMB: rssDelta
        )
    }

    private func mb(_ bytes: Int) -> Double {
        Double(bytes) / 1_048_576.0
    }

    private func report(_ metric: String, _ detail: String) {
        print("SYNCSCALE \(metric): \(detail)")
    }

    private func residentMegabytes() -> Double? {
        #if canImport(Darwin)
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Double(info.resident_size) / 1_048_576.0
        #else
        guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) else { return nil }
        for line in status.split(separator: "\n") where line.hasPrefix("VmRSS:") {
            let digits = line.filter(\.isNumber)
            return Double(digits).map { $0 / 1024.0 }
        }
        return nil
        #endif
    }
}
