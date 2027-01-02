import Foundation
import XCTest
@testable import MomentsCore

/// An older library put back by hand beside the newer sync progress
/// (``LibraryNote``): what came since stays in iCloud and on the other
/// devices, and comes back here.
final class LibraryNoteTests: XCTestCase {
    private var root: URL!
    private var server: InMemorySyncServer!

    override func setUpWithError() throws {
        root = SyncFixtures.temporaryFolder()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        server = InMemorySyncServer()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// A library as the app's store keeps it: its records, and its saves.
    private struct Library {
        var records: [SyncRecord]
        var saves: [LibrarySave]
    }

    private let old = Library(
        records: [SyncFixtures.trip("t1"), SyncFixtures.media("m1", trip: "t1"), SyncFixtures.memory("rewritten", media: "m1", text: "old words")],
        saves: [LibrarySave(number: 1, time: 10)]
    )

    private func mac(_ library: Library, space: SyncSpace) throws -> SimulatedDevice {
        let account: URL = SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.ownerAccount)
        try SyncStateStore(folder: account).saveSettings(SyncStateStore.Settings(
            scope: .selectedTrips(["t1"]), partnerAccountID: SyncFixtures.partnerAccount, role: .owner
        ))
        let folder: URL = space == .own
            ? SyncStateStore.engineFolder(accountFolder: account, space: .own)
            : SyncStateStore.engineFolder(accountFolder: account, role: .owner)
        let device = try SimulatedDevice(
            account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, server: server,
            database: .privateDatabase, records: library.records, stateFolder: folder, space: space
        )
        let root: URL = self.root
        device.local.onServerVersionsSave = { try LibraryNote(newest: XCTUnwrap(library.saves.last)).write(root: root) }
        return device
    }

    private func sync(_ device: SimulatedDevice, space: SyncSpace, scale: Bool) throws {
        device.driver.fetch()
        func keys() -> Set<SyncRecordKey> {
            let records: [SyncRecord] = Array(device.local.records.values)
            return space == .own ? Set(records.map(\.key)) : SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: records)
        }
        _ = try device.coordinator.finishCatchingUpAfterRestore(localRecords: Array(device.local.records.values), sharedKeys: keys())
        let records: [SyncRecord] = Array(device.local.records.values)
        if scale {
            device.coordinator.reconcileSharedSnapshot(records, keys: keys(), memoryChanges: nil)
        } else {
            device.coordinator.updateSharedKeys(keys())
            device.coordinator.reconcile(localRecords: records)
        }
        device.driver.send()
        try device.coordinator.flush(force: true)
    }

    private func anOlderLibraryIsPutBack(space: SyncSpace, scale: Bool) throws {
        let first: SimulatedDevice = try mac(old, space: space)
        try sync(first, space: space, scale: scale)
        let other: SimulatedDevice = space == .own
            ? try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, server: server, database: .privateDatabase, space: .own)
            : try SimulatedDevice(account: SyncFixtures.partnerAccount, partner: SyncFixtures.ownerAccount, server: server, database: .sharedDatabase)

        // The Mac goes on: 40 new memories, one rewritten, in a later save.
        for index in 0..<40 { first.local.write(SyncFixtures.memory("new\(index)", media: "m1", text: "new \(index)", at: 50)) }
        first.local.write(SyncFixtures.memory("rewritten", media: "m1", text: "new words", at: 50))
        let newer = Library(records: Array(first.local.records.values), saves: old.saves + [LibrarySave(number: 2, time: 20)])
        let second: SimulatedDevice = try mac(newer, space: space)
        try sync(second, space: space, scale: scale)
        other.driver.fetch()
        XCTAssertEqual(other.local.records.values.filter { $0.type == .memory }.count, 41)

        // An ordinary launch is no alarm.
        XCTAssertFalse(try LibraryNote.isOfAnotherLibrary(root: root, holds: { newer.saves.contains($0.newest) }))
        // The old file is back; the app checks before it opens it.
        XCTAssertTrue(try LibraryNote.isOfAnotherLibrary(root: root, holds: { old.saves.contains($0.newest) }))
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(1_000))
        XCTAssertNil(try LibraryNote.read(root: root))
        let back: SimulatedDevice = try mac(old, space: space)
        try sync(back, space: space, scale: scale)
        try sync(back, space: space, scale: scale)
        other.driver.fetch()

        for device in [back, other] {
            XCTAssertEqual(device.local.records.values.filter { $0.type == .memory }.count, 41)
            XCTAssertEqual(device.text(of: "rewritten"), "new words")
        }
        XCTAssertFalse(back.coordinator.state.isCatchingUpAfterRestore)

        // From here on a deletion is one again, also of many.
        for index in 0..<40 { back.local.remove(SyncRecordKey(.memory, "new\(index)")) }
        try sync(back, space: space, scale: scale)
        other.driver.fetch()
        XCTAssertEqual(other.local.records.values.filter { $0.type == .memory }.map(\.id), ["rewritten"])
    }

    func testAnOlderLibraryInTheSharedZone() throws { try anOlderLibraryIsPutBack(space: .shared, scale: false) }
    func testAnOlderLibraryInTheSharedZoneAsTheAppReconciles() throws { try anOlderLibraryIsPutBack(space: .shared, scale: true) }
    func testAnOlderLibraryInTheOwnZone() throws { try anOlderLibraryIsPutBack(space: .own, scale: false) }

    /// Damaged but still opening: see the same for the shared zone in
    /// ``RestoreFromBackupSyncTests``.
    func testInTheOwnZoneALibraryThatStillOpensSendsWhatItAloneHas() throws {
        let first: SimulatedDevice = try mac(old, space: .own)
        try sync(first, space: .own, scale: false)
        first.local.write(SyncFixtures.memory("unsent", media: "m1", text: "written offline", at: 50))
        let library = Library(records: Array(first.local.records.values), saves: old.saves)
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(1_000), rebuildingEmptyLibrary: true)
        let back: SimulatedDevice = try mac(library, space: .own)
        XCTAssertTrue(back.coordinator.state.isRebuildingEmptyLibrary)
        for _ in 0..<2 { try sync(back, space: .own, scale: false) }
        XCTAssertFalse(back.coordinator.state.isCatchingUpAfterRestore)
        XCTAssertEqual(Set(back.local.records.keys), Set(library.records.map(\.key)), "nothing is taken away here")
        XCTAssertNotNil(server.record(type: .memory, recordName: SyncRecordName.make(type: .memory, id: "unsent")))
    }

    /// The note is on disk before the server versions, and they are not
    /// written without it.
    func testTheNoteGoesFirst() throws {
        let device: SimulatedDevice = try mac(old, space: .shared)
        let bases: URL = device.folder.appendingPathComponent("bases", isDirectory: true)
        func basesOnDisk() -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: bases.path)) ?? []).count }
        struct Full: Error {}
        device.local.onServerVersionsSave = { throw Full() }
        XCTAssertThrowsError(try sync(device, space: .shared, scale: false))
        XCTAssertEqual(basesOnDisk(), 0)
        var before: Int?
        var asked = 0
        device.local.onServerVersionsSave = { asked += 1; before = basesOnDisk() }
        try device.coordinator.flush(force: true)
        XCTAssertEqual(before, 0)
        XCTAssertGreaterThan(basesOnDisk(), 0)
        try device.coordinator.flush(force: true)
        XCTAssertEqual(asked, 1, "nothing new to write, nothing to note")
    }

    func testWithoutANoteThereIsNoAlarmAndADamagedOneIsOne() throws {
        XCTAssertFalse(try LibraryNote.isOfAnotherLibrary(root: root, holds: { _ in false }))
        try Data("not a note".utf8).write(to: root.appendingPathComponent(LibraryNote.fileName))
        XCTAssertTrue(try LibraryNote.isOfAnotherLibrary(root: root, holds: { _ in true }))
        let note = LibraryNote(newest: LibrarySave(number: 3, time: 0.1), inMainFile: LibrarySave(number: 2, time: 700_000_000.123456))
        try note.write(root: root)
        XCTAssertEqual(try LibraryNote.read(root: root), note)
        struct NotNow: Error {}
        XCTAssertThrowsError(try LibraryNote.isOfAnotherLibrary(root: root, holds: { _ in throw NotNow() }), "no answer is not a no")
        let none: URL = root.appendingPathComponent("never-synced")
        try note.write(root: none)
        XCTAssertFalse(FileManager.default.fileExists(atPath: none.path))
    }

    /// Posts not sent yet are words, not progress.
    func testARestoreKeepsTheListOfUnsentDailyPosts() throws {
        _ = try mac(old, space: .shared)
        let account: URL = SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.ownerAccount)
        let unsent: URL = account.appendingPathComponent(SyncStateStore.unsentDailyPostsFileName)
        try Data("unsent".utf8).write(to: unsent)
        try Data("progress".utf8).write(to: account.appendingPathComponent("orphans.json"))
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(1_000))
        XCTAssertEqual(try Data(contentsOf: unsent), Data("unsent".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: account.path).sorted(), ["daily-send-unsent.json", "owner", "settings.json"])
    }
}
