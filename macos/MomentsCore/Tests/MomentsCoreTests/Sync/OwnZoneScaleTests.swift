import Foundation
import XCTest
@testable import MomentsCore

/// One person's whole own zone on the in-memory server: how long the scope,
/// the first upload, a pass with nothing changed, a single edit and a new
/// phone's download take on the CPU, and how big the sync state gets. The
/// network is not part of it (that is the real-iCloud test, plan package
/// M3), and neither is turning the app's stored models into sync records or
/// CloudKit records (measure that on a Mac in M2). The library has about
/// three own-zone records per photo, as the plan estimates for a real one.
/// CI runs it on 2,000 photos to keep the path working; for the plan's
/// numbers run it on 50,000:
///
///     MOMENTS_OWN_ZONE_SCALE=50000 swift test -c release --filter OwnZoneScaleTests
///
/// Each line it prints starts with `OWNZONE`.
final class OwnZoneScaleTests: XCTestCase {
    private var photos: Int {
        Int(ProcessInfo.processInfo.environment["MOMENTS_OWN_ZONE_SCALE"] ?? "") ?? 2_000
    }

    private let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount)

    func testTheWholeOwnZoneOnTheInMemoryServer() throws {
        let count: Int = photos
        let library = OwnZoneLibrary.make(side: .inviter, photos: count, otherPhotos: count / 5, seed: 42, richness: 5)
        let scope = OwnZoneScope(accounts: accounts, othersTrips: library.othersTrips)
        report("library", "\(count) own photos, \(count / 5) of the other person's, \(library.records.count) records in all")

        // The scope over the whole library.
        var keys = Set<SyncRecordKey>()
        let scopeSeconds: Double = fastest(of: 3) { keys = scope.includedKeys(records: library.records) }
        report("scope", String(format: "%.3f s for %d records, %d belong (%.1f per own photo)",
                               scopeSeconds, library.records.count, keys.count, Double(keys.count) / Double(count)))
        let local = InMemorySyncLocalStore(library.records)
        func view(_ keys: Set<SyncRecordKey>) -> [SyncRecord] {
            local.records.values.filter { (record: SyncRecord) -> Bool in keys.contains(record.key) }
        }

        // First upload from the Mac.
        let folder: URL = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state: SyncStateStore = try SyncStateStore(folder: folder)
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .own, local: local)
        let server = InMemorySyncServer()
        let driver = InMemorySyncDriver(coordinator: coordinator, server: server)
        let uploadSeconds: Double = try timed {
            coordinator.updateSharedKeys(keys)
            coordinator.reconcile(localRecords: view(keys))
            while !coordinator.pending.isEmpty {
                driver.send()
            }
            try coordinator.flush()
        }
        XCTAssertEqual(server.recordCount, keys.count, "the zone holds exactly the scope")
        let stateBytes: Int = folderBytes(folder)
        // CloudKit takes at most 400 records a request.
        let requests: Int = (server.recordCount + 399) / 400
        report("first upload", String(format: "%.2f s for %d records (at least %d CloudKit requests); sync state on disk %.1f MB",
                                      uploadSeconds, server.recordCount, requests, Double(stateBytes) / 1_048_576))
        report("record size", String(format: "about %.1f MB in the zone, as JSON of the records sent", Double(wireBytes(view(keys))) / 1_048_576))

        // A pass with nothing changed: what the app does today after every
        // save (scope, then compare every record with the zone's copy).
        var idleSeconds: Double = .infinity
        for _ in 0..<3 {
            let seconds: Double = try timed {
                let again: Set<SyncRecordKey> = scope.includedKeys(records: Array(local.records.values))
                coordinator.updateSharedKeys(again)
                coordinator.reconcile(localRecords: view(again))
                try coordinator.flush()
            }
            idleSeconds = min(idleSeconds, seconds)
        }
        XCTAssertTrue(coordinator.pending.isEmpty, "nothing changed, nothing to send")
        report("full pass, nothing changed", String(format: "%.2f s (fastest of 3)", idleSeconds))

        // One edit, the incremental way: only the changed record is looked
        // at. The own zone takes it when it holds it already or the rule
        // says it belongs, never by the coordinator's "rests on something in
        // the zone" join (which would let the other person's photo in
        // through this person's trip); an undecided one waits for the next
        // full pass, as there.
        coordinator.pushOnly = { [local, coordinator] (record: SyncRecord) -> Bool in
            if coordinator.isInZone(record.key) { return true }
            return scope.verdict(for: record, lookup: { (key: SyncRecordKey) -> SyncRecord? in local.record(for: key) }) == .belongs
        }
        let mine: SyncRecord = try XCTUnwrap(local.records.values.first { (record: SyncRecord) -> Bool in
            record.type == .memory && keys.contains(record.key)
        })
        let theirs: SyncRecord = try XCTUnwrap(local.records.values.first { (record: SyncRecord) -> Bool in
            record.type == .mediaItem && !keys.contains(record.key)
        })
        var edited: SyncRecord = mine
        edited["text"] = .string("edited words")
        edited["updatedAt"] = .date(SyncFixtures.at(500))
        var theirsEdited: SyncRecord = theirs
        theirsEdited["timeZoneIdentifier"] = .string("Etc/GMT-2")
        theirsEdited["updatedAt"] = .date(SyncFixtures.at(500))
        let editSeconds: Double = try timed {
            local.write(edited)
            coordinator.localRecordChanged(edited.key)
            local.write(theirsEdited)
            coordinator.localRecordChanged(theirsEdited.key)
            driver.send()
            try coordinator.flush()
        }
        let onServer: SyncRecord? = server.record(type: .memory, recordName: SyncRecordName.make(type: .memory, id: mine.id))
        XCTAssertEqual(onServer?["text"], .string("edited words"))
        XCTAssertNil(server.record(type: .mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: theirs.id)),
                     "the other person's photo stays out of the zone")
        report("one edit, incremental", String(format: "%.4f s, sent and its state saved", editSeconds))

        // A new phone downloads the whole zone. The growth of resident
        // memory across this step is roughly what the phone holds: its
        // records (in the app they are on disk) and its sync state.
        let residentBeforePhone: Double? = residentMegabytes()
        let phoneFolder: URL = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: phoneFolder) }
        let phoneLocal = InMemorySyncLocalStore()
        let phoneCoordinator = SyncCoordinator(
            accounts: accounts, state: try SyncStateStore(folder: phoneFolder), database: .privateDatabase, space: .own, local: phoneLocal
        )
        phoneCoordinator.pushOnly = { (_: SyncRecord) -> Bool in false }
        let phoneDriver = InMemorySyncDriver(coordinator: phoneCoordinator, server: server)
        let downloadSeconds: Double = try timed {
            phoneDriver.fetch()
            try phoneCoordinator.flush()
        }
        XCTAssertEqual(phoneLocal.records.count, keys.count)
        let theirsOnPhone: Int = phoneLocal.records.values.filter { (record: SyncRecord) -> Bool in
            record.type == .mediaItem && accounts.role(of: record["ownerAccountID"]?.stringValue) != .me
        }.count
        XCTAssertEqual(theirsOnPhone, 0, "no photo of the other person's on the new phone")
        report("new phone download", String(format: "%.2f s for %d records; its sync state %.1f MB",
                                            downloadSeconds, phoneLocal.records.count, Double(folderBytes(phoneFolder)) / 1_048_576))
        if let rss = residentMegabytes() {
            let growth: Double = rss - (residentBeforePhone ?? rss)
            report("memory", String(format: "%.0f MB resident at the end; the phone step added %.0f MB", rss, growth))
        }
    }

    // MARK: Measuring

    private func report(_ what: String, _ detail: String) {
        print("OWNZONE \(what): \(detail)")
    }

    private func timed(_ body: () throws -> Void) throws -> Double {
        let start = Date()
        try body()
        return Date().timeIntervalSince(start)
    }

    private func timedNoThrow(_ body: () -> Void) -> Double {
        let start = Date()
        body()
        return Date().timeIntervalSince(start)
    }

    private func fastest(of runs: Int, _ body: () -> Void) -> Double {
        var best: Double = .infinity
        for _ in 0..<runs { best = min(best, timedNoThrow(body)) }
        return best
    }

    private func folderBytes(_ folder: URL) -> Int {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total = 0
        for case let url as URL in walker {
            total += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return total
    }

    private func wireBytes(_ records: [SyncRecord]) -> Int {
        let encoder = JSONEncoder()
        return records.reduce(0) { (total: Int, record: SyncRecord) -> Int in
            total + ((try? encoder.encode(accounts.toWire(record)))?.count ?? 0)
        }
    }

    /// Linux only; nil elsewhere.
    private func residentMegabytes() -> Double? {
        guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) else { return nil }
        for line in status.split(separator: "\n") where line.hasPrefix("VmRSS:") {
            let digits: String = line.filter(\.isNumber)
            return Double(digits).map { (kilobytes: Double) -> Double in kilobytes / 1024 }
        }
        return nil
    }
}
