import Foundation
import XCTest
@testable import MomentsCore

/// Both people with several devices each, in a random order of sharing and
/// unsharing, writing, changing and deleting by hand, offline spells,
/// relaunches and half-done syncs. At the end the chapters are shared again:
/// nobody's own words may be missing on any of their devices, and nothing
/// the partner deleted by hand may be back. One coordinator per zone, wired as
/// `CloudSyncEngine` does.
final class OwnWordsRandomTests: XCTestCase {
    private typealias F = SyncFixtures

    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z: UInt64 = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ count: Int) -> Int { Int(next() % UInt64(count)) }
    }

    private final class Device {
        let isOwner: Bool, isMac: Bool, sharedZone: InMemorySyncServer, ownZone: InMemorySyncServer
        let root: URL = SyncFixtures.temporaryFolder()
        var disk: [SyncRecord]
        var local: InMemorySyncLocalStore!
        var shared: SyncCoordinator!, own: SyncCoordinator!
        var writers: [PhoneSyncWriter] = []
        var tokens: [Bool: Int] = [false: 0, true: 0]
        var trips: Set<String> = []

        init(isOwner: Bool, isMac: Bool, sharedZone: InMemorySyncServer, ownZone: InMemorySyncServer, rows: [SyncRecord] = []) throws {
            self.isOwner = isOwner; self.isMac = isMac; self.sharedZone = sharedZone; self.ownZone = ownZone; disk = rows
            try open()
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        /// Also a relaunch: what was not saved is lost.
        func open() throws {
            local = InMemorySyncLocalStore(disk)
            local.deletesAlongAsTheAppDoes = true
            local.keepsOwnMemoriesWithoutPhoto = true
            let me: String = isOwner ? F.ownerAccount : F.partnerAccount, other: String = isOwner ? F.partnerAccount : F.ownerAccount
            let accounts = SyncAccountMap(currentAccountID: me, partnerAccountID: other)
            shared = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: root.appendingPathComponent("shared")),
                                     database: isOwner ? .privateDatabase : .sharedDatabase, space: .shared, local: local)
            own = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: root.appendingPathComponent("own")),
                                  database: .privateDatabase, space: .own, local: local)
            let sharedOne: SyncCoordinator = shared, ownOne: SyncCoordinator = own
            shared.otherZonesHold = { [unowned ownOne] (key: SyncRecordKey) -> Bool in ownOne.isInZone(key) }
            own.otherZonesHold = { [unowned sharedOne] (key: SyncRecordKey) -> Bool in sharedOne.isInZone(key) }
            shared.ownZoneVersion = { [unowned ownOne] (key: SyncRecordKey) -> SyncRecord? in ownOne.state.base(for: key) }
            shared.ownZoneDropped = { [unowned ownOne] (key: SyncRecordKey) -> Bool in ownOne.hasDropped(key) }
            guard !isMac else { return }
            let belongs = { [unowned self] (record: SyncRecord) -> Bool in
                self.ownScope().verdict(for: record, lookup: { (key: SyncRecordKey) -> SyncRecord? in self.local.record(for: key) }) == .belongs
            }
            writers = [PhoneSyncWriter(coordinator: shared, zone: .shared), PhoneSyncWriter(coordinator: own, zone: .own(belongs: belongs))]
        }

        func save() throws {
            disk = Array(local.records.values)
            for coordinator in [shared!, own!] {
                coordinator.librarySaved()
                try coordinator.flush(force: true)
            }
        }

        func ownScope() -> OwnZoneScope {
            var others = Set<String>()
            if !isOwner {
                others = OwnZoneScope.receivedTrips(records: Array(local.records.values), accounts: own.accounts)
                for key in local.records.keys where key.type == .trip && shared.isInZone(key) { others.insert(key.id) }
            }
            return OwnZoneScope(accounts: own.accounts, othersTrips: others)
        }

        /// As the app takes a fetch: what was saved, then the deletions,
        /// photos first, each in any order.
        func fetch(own isOwn: Bool, _ random: inout Generator) throws {
            let coordinator: SyncCoordinator = isOwn ? own : shared
            guard let result = (isOwn ? ownZone : sharedZone).changes(since: tokens[isOwn]!) else { return }
            var deleted: [(SyncRecordType, String)] = []
            for change in result.changes.shuffled(using: &random) {
                switch change {
                case .saved(let record, let name, let fields): _ = coordinator.fetched(record, recordName: name, systemFields: fields)
                case .deleted(let type, let name): deleted.append((type, name))
                }
            }
            for (type, name) in SyncCoordinator.photosFirst(deleted, type: { (row: (SyncRecordType, String)) -> SyncRecordType? in row.0 }) {
                coordinator.fetchedDeletion(type: type, recordName: name)
            }
            tokens[isOwn] = result.token
            coordinator.zoneIsComplete = true
            coordinator.noteCompletedRead()
            let isMac: Bool = self.isMac
            coordinator.settleDroppedAfterFetch { [unowned coordinator] (record: SyncRecord) -> Bool in
                isMac && !isOwn && ZoneSharedLocalStore.linkWasDeleted(record, zoneHolds: { (key: SyncRecordKey) -> Bool in coordinator.isInZone(key) })
            }
            for writer in writers { writer.catchUp(localRecords: Array(local.records.values)) }
            try save()
        }

        func pass(snapshot: Bool) throws {
            guard isMac else { return }
            let rows: [SyncRecord] = Array(local.records.values)
            let inZone: [String] = rows.filter { (row: SyncRecord) -> Bool in row.type == .trip && shared.isInZone(row.key) }.map(\.id)
            let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(isOwner ? trips : Set(inZone)), records: rows)
            shared.releaseHolds(outside: keys)
            if snapshot { shared.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil) } else {
                shared.updateSharedKeys(keys)
                shared.reconcile(localRecords: rows)
            }
            let after: [SyncRecord] = Array(local.records.values)
            let ownKeys: Set<SyncRecordKey> = ownScope().includedKeys(records: after)
            own.releaseHolds(outside: ownKeys)
            own.updateSharedKeys(ownKeys)
            own.reconcile(localRecords: after.filter { (row: SyncRecord) -> Bool in ownKeys.contains(row.key) })
            try save()
        }

        func send() throws {
            for (coordinator, zone) in [(shared!, sharedZone), (own!, ownZone)] {
                InMemorySyncDriver(coordinator: coordinator, server: zone).send()
            }
            try save()
        }

        func write(_ record: SyncRecord) throws {
            local.write(record)
            for writer in writers { writer.saved([record.key], deleted: []) }
            try save()
        }

        /// Deleted by hand, with what the app deletes along.
        func delete(_ key: SyncRecordKey) throws {
            let before = Set(local.records.keys)
            local.applyDeletion(key)
            for writer in writers { writer.saved([], deleted: before.subtracting(local.records.keys)) }
            try save()
        }
    }

    /// One text as its writer left it: the latest wording, or deleted.
    private struct Written {
        var text: String, isHis: Bool, photo: String, deleted = false
        /// Changed on a device that didn't have the latest state: which one
        /// wins is not what this test is about.
        var isDisputed = false
    }

    private func run(_ seed: UInt64, snapshot: Bool) throws -> [String] {
        var random = Generator(state: seed &* 7_919 &+ 3)
        let sharedZone = InMemorySyncServer(), zones: [InMemorySyncServer] = [InMemorySyncServer(), InMemorySyncServer()]
        func make(_ isOwner: Bool, _ isMac: Bool, _ rows: [SyncRecord] = []) throws -> Device {
            try Device(isOwner: isOwner, isMac: isMac, sharedZone: sharedZone, ownZone: zones[isOwner ? 0 : 1], rows: rows)
        }
        let his: [SyncRecord] = [F.trip("t1"), F.trip("t2"), F.media("p", trip: "t1"), F.media("q", trip: "t2"), F.memory("hism", media: "p", text: "his0")]
        let devices: [Device] = [try make(true, true, his), try make(true, true), try make(true, false),
                                 try make(false, true, [F.trip("home")]), try make(false, true), try make(false, false)]
        let all: Set<String> = ["t1", "t2"]
        func whole(_ device: Device) throws {
            for own in [false, true] { try device.fetch(own: own, &random) }
            try device.pass(snapshot: snapshot)
            try device.send()
        }
        func settle(_ rounds: Int) throws { for _ in 0..<rounds { for device in devices { try whole(device) } } }
        for device in devices where device.isOwner { device.trips = all }
        try settle(3)
        try devices[3].write(F.media("h", trip: "t1"))
        try settle(3)

        var written: [SyncRecordKey: Written] = [SyncRecordKey(.memory, "hism"): Written(text: "his0", isHis: true, photo: "p")]
        var seconds = 100.0
        var gone = Set<String>()
        for step in 0..<26 {
            seconds += 10
            let device: Device = devices[random.below(6)]
            let photo: String = ["p", "q", "h"][random.below(3)]
            let own: [SyncRecordKey] = written.keys.sorted().filter { (key: SyncRecordKey) -> Bool in
                guard written[key]!.isHis == device.isOwner, let row = device.local.record(for: key) else { return false }
                // Only what the person can see.
                if row.type == .collectionMemory { return device.local.record(for: SyncRecordKey(.trip, "t1")) != nil }
                return ([row] + row.anchorKeys().compactMap { (up: SyncRecordKey) -> SyncRecord? in device.local.record(for: up) })
                    .contains { (each: SyncRecord) -> Bool in each.string("mediaID").map { device.local.record(for: SyncRecordKey(.mediaItem, $0)) != nil } ?? false }
            }
            switch random.below(20) {
            case 0, 1, 2:
                guard device.local.record(for: SyncRecordKey(.mediaItem, photo)) != nil else { continue }
                let text = "w\(step)"
                let kind = random.below(4)
                var row: SyncRecord = F.memory("m\(step)", media: photo, text: text, at: seconds)
                if kind == 1 {
                    row = PhoneRuleFixtures.photoNote("n\(step)", media: photo)
                    row["text"] = .string(text)
                    row["updatedAt"] = .date(F.at(seconds))
                } else if kind == 2, photo == "p", device.local.record(for: SyncRecordKey(.memory, "hism")) != nil {
                    row = F.comment("c\(step)", memory: "hism", text: text, at: seconds)
                }
                if kind == 3, !device.isOwner, device.local.record(for: SyncRecordKey(.trip, "t1")) != nil {
                    row = PhoneRuleFixtures.chapterNote("t\(step)", trip: "t1")
                    row["text"] = .string(text)
                    row["updatedAt"] = .date(F.at(seconds))
                }
                try device.write(row)
                written[row.key] = Written(text: text, isHis: device.isOwner, photo: row.type == .collectionMemory ? "p" : photo)
            case 3, 4:
                guard !own.isEmpty else { continue }
                let key: SyncRecordKey = own[random.below(own.count)]
                var row: SyncRecord = device.local.record(for: key)!
                if written[key]!.deleted || row.string("text") != written[key]!.text { written[key]!.isDisputed = true }
                written[key]!.text = "w\(step)"
                row["text"] = .string("w\(step)")
                row["updatedAt"] = .date(F.at(seconds))
                try device.write(row)
            case 5:
                // A comment's memory stays: a reply without it is not seen.
                let some: [SyncRecordKey] = own.filter { (key: SyncRecordKey) -> Bool in key.id != "hism" }
                guard !some.isEmpty else { continue }
                let key: SyncRecordKey = some[random.below(some.count)]
                if device.local.record(for: key)!.string("text") != written[key]!.text { written[key]!.isDisputed = true }
                try device.delete(key)
                written[key]!.deleted = true
            case 6, 7:
                var trips: Set<String> = devices[0].trips
                let trip: String = random.below(3) > 0 ? "t1" : "t2"
                if trips.remove(trip) == nil { trips.insert(trip) }
                // The choice reaches his other Mac now, or with the next one.
                for each in devices[0..<3] where each === devices[0] || random.below(2) == 0 { each.trips = trips }
            case 8:
                // He moves a photo of his, she one of hers.
                guard var row = device.local.record(for: SyncRecordKey(.mediaItem, photo)), device.isMac, (photo == "h") == !device.isOwner else { continue }
                let targets: [String] = device.isOwner ? ["t1", "t2"] : ["t1", "home"]
                let target: String = targets[random.below(2)]
                guard device.local.record(for: SyncRecordKey(.trip, target)) != nil else { continue }
                row["tripID"] = .reference(target)
                row["updatedAt"] = .date(F.at(seconds))
                try device.write(row)
            case 9:
                // Deleted for good, seldom.
                guard device.isMac, photo != "p", (photo == "h") == !device.isOwner, random.below(3) == 0,
                      device.local.record(for: SyncRecordKey(.mediaItem, photo)) != nil else { continue }
                try device.delete(SyncRecordKey(.mediaItem, photo))
                gone.insert(photo)
            case 10: try device.open()
            case 11, 12: try device.fetch(own: random.below(2) == 0, &random)
            case 13:
                try device.pass(snapshot: snapshot)
                try device.send()
            default: try whole(device)
            }
        }
        for device in devices where device.isOwner { device.trips = all }
        try settle(4)
        if var row = devices[3].local.record(for: SyncRecordKey(.mediaItem, "h")), row.string("tripID") != "t1" {
            row["tripID"] = .reference("t1")
            row["updatedAt"] = .date(F.at(seconds + 10))
            try devices[3].write(row)
        }
        try settle(4)

        var problems: [String] = []
        for device in devices {
            let name = (device.isOwner ? "his " : "her ") + (device.isMac ? "Mac" : "iPhone") + (device === devices[1] || device === devices[4] ? " 2" : "")
            for (key, state) in written where state.isHis == device.isOwner && !state.isDisputed {
                let row: SyncRecord? = device.local.record(for: key)
                // Words on one's own photo travel through two zones and have
                // races of their own: here they only must not be lost.
                let isOnOwnPhoto: Bool = state.isHis == (state.photo != "h")
                if state.deleted {
                    // His, deleted just before the photo's removal reached the
                    // device, can come back (`lostWhatItHangsOff`).
                    if row != nil, !isOnOwnPhoto, !state.isHis { problems.append("\(name): \(key) deleted by hand is back") }
                    continue
                }
                if isOnOwnPhoto, row != nil || gone.contains(state.photo) { continue }
                if row?.string("text") == state.text { continue }
                // On a photo the other person deleted for good: what never
                // went out before that stays on the device it was written on.
                if gone.contains(state.photo), devices.contains(where: { (each: Device) -> Bool in
                    each.isOwner == state.isHis && each.local.record(for: key)?.string("text") == state.text
                }) { continue }
                problems.append("\(name): \(key) should say \(state.text), says \(row?.string("text") ?? "nothing")")
            }
        }
        return problems
    }

    func testNobodysWordsAreLostAndWhatSheDeletedStaysDeleted() throws {
        let count = Int(ProcessInfo.processInfo.environment["SEEDS"] ?? "") ?? 100
        let first = Int(ProcessInfo.processInfo.environment["FIRST"] ?? "") ?? 0
        var failed = 0
        for seed in first..<(first + count) {
            for snapshot in [true, false] {
                let problems: [String] = try run(UInt64(seed), snapshot: snapshot)
                if !problems.isEmpty {
                    failed += 1
                    if failed <= 12 { XCTFail("seed \(seed), snapshot \(snapshot): " + problems.sorted().joined(separator: "; ")) }
                }
            }
        }
        print("failed runs: \(failed) of \(count * 2)")
    }
}
