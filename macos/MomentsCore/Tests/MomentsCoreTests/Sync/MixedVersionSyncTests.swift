import Foundation
import XCTest
@testable import MomentsCore

// Old and new builds syncing one zone (package S1). His Mac, his iPhone and
// her Mac each list themselves in the zone's device list and stamp what
// they send with the sync format it is written in. These tests run builds
// that read format 1 next to builds that read format 2, as two people who
// never update on the same day would: format 2 here means nothing more than
// "a newer build", the records are the same.
//
// All records are synthetic.

/// One device, over a library and a sync state folder that outlive a launch:
/// ``relaunch(reads:)`` quits the app and opens it again, maybe as a newer
/// build, keeping the library, the queue, the device list file and where
/// the engine's fetches had got to. The state lies in the app's folders
/// (`Sync/account-<hash>/<role>` beside the account's settings), so a
/// restore from a backup can forget it as the app does.
final class FormatModelDevice {
    let deviceID: String
    let isOwner: Bool
    let local: InMemorySyncLocalStore
    let server: InMemorySyncServer
    /// The library's `Sync` folder.
    let root: URL
    /// The engine's folder in it.
    let folder: URL
    private(set) var coordinator: SyncCoordinator
    private(set) var formats: SyncDeviceRegistry?
    private(set) var driver: InMemorySyncDriver

    /// `reads` nil is a build from before device lists (0.10 and earlier).
    init(deviceID: String, isOwner: Bool, reads: Int?, server: InMemorySyncServer, records: [SyncRecord] = []) throws {
        let root: URL = SyncFixtures.temporaryFolder()
        let account: URL = SyncStateStore.accountFolder(root: root, accountID: isOwner ? SyncFixtures.ownerAccount : SyncFixtures.partnerAccount)
        let role: SyncStateStore.Role = isOwner ? .owner : .participant
        try SyncStateStore(folder: account).saveSettings(SyncStateStore.Settings(
            scope: .wholeLibrary,
            partnerAccountID: isOwner ? SyncFixtures.partnerAccount : SyncFixtures.ownerAccount,
            role: role,
            zoneOwnerName: isOwner ? nil : SyncFixtures.ownerAccount
        ))
        let folder: URL = SyncStateStore.engineFolder(accountFolder: account, role: role)
        let local = InMemorySyncLocalStore(records)
        self.deviceID = deviceID
        self.isOwner = isOwner
        self.local = local
        self.server = server
        self.root = root
        self.folder = folder
        (coordinator, formats, driver) = try Self.launch(
            deviceID: deviceID, isOwner: isOwner, reads: reads, server: server, folder: folder, local: local, token: 0
        )
        shareWhatIsHere()
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    private static func launch(
        deviceID: String, isOwner: Bool, reads: Int?, server: InMemorySyncServer, folder: URL, local: InMemorySyncLocalStore, token: Int
    ) throws -> (SyncCoordinator, SyncDeviceRegistry?, InMemorySyncDriver) {
        let state: SyncStateStore = try SyncStateStore(folder: folder)
        let account: String = isOwner ? SyncFixtures.ownerAccount : SyncFixtures.partnerAccount
        let partner: String = isOwner ? SyncFixtures.partnerAccount : SyncFixtures.ownerAccount
        let accounts = SyncAccountMap(currentAccountID: account, partnerAccountID: partner)
        let database: SyncDatabaseScope = isOwner ? .privateDatabase : .sharedDatabase
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: database, local: local)
        var formats: SyncDeviceRegistry?
        if let reads {
            formats = SyncDeviceRegistry(
                file: state.deviceListFile, deviceID: deviceID, platform: "macOS",
                appVersion: "build-reads-\(reads)", reads: reads, oldestWritable: 1
            )
        }
        coordinator.formats = formats
        let driver = InMemorySyncDriver(coordinator: coordinator, server: server, token: token)
        return (coordinator, formats, driver)
    }

    /// Quits and opens the app again; with `reads`, as another build.
    func relaunch(reads: Int?) throws {
        try coordinator.flush()
        (coordinator, formats, driver) = try Self.launch(
            deviceID: deviceID, isOwner: isOwner, reads: reads, server: server, folder: folder, local: local, token: driver.token
        )
        shareWhatIsHere()
    }

    /// The library is restored from a backup holding `backup`: the app
    /// forgets how far sync had got, the engine's token and the device list
    /// with the rest (`SyncStateStore.forgetProgressAfterRestore`), and
    /// opens again on the same build, catching up with the zone.
    func restore(backup: [SyncRecord]) throws {
        try coordinator.flush()
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(0))
        for key in Array(local.records.keys) { local.remove(key) }
        for record in backup { local.write(record) }
        (coordinator, formats, driver) = try Self.launch(
            deviceID: deviceID, isOwner: isOwner, reads: formats?.reads, server: server, folder: folder, local: local, token: 0
        )
    }

    /// The app's step after a fetch while catching up after a restore: once
    /// the whole zone is here, what left it meanwhile leaves this device.
    @discardableResult
    func finishCatchingUp() throws -> Bool {
        let records: [SyncRecord] = Array(local.records.values)
        let keys: Set<SyncRecordKey> = SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: records)
        return try coordinator.finishCatchingUpAfterRestore(localRecords: records, sharedKeys: keys)
    }

    /// He shares his whole library; she shares back what she has of it.
    func shareWhatIsHere() {
        let keys: Set<SyncRecordKey> = SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: Array(local.records.values))
        coordinator.updateSharedKeys(keys)
    }

    /// Fetch, then send, as the app does on launch and after a push.
    func sync(at seconds: Double) {
        driver.fetch()
        shareWhatIsHere()
        driver.send(now: SyncFixtures.at(seconds))
    }

    func edit(_ record: SyncRecord) {
        local.write(record)
        coordinator.localRecordChanged(record.key)
    }

    func text(of memoryID: String) -> String? {
        local.record(for: SyncRecordKey(.memory, memoryID))?["text"]?.stringValue
    }
}

final class MixedVersionSyncTests: XCTestCase {
    private static let day: Double = 24 * 60 * 60

    private var zone: InMemorySyncServer!
    private var hisMac: FormatModelDevice!
    private var hisPhone: FormatModelDevice!
    private var herMac: FormatModelDevice!

    private static let hisMacID = "00000000-0000-4000-8000-00000000000a"
    private static let hisPhoneID = "00000000-0000-4000-8000-00000000000b"
    private static let herMacID = "00000000-0000-4000-8000-00000000000c"

    private func library() -> [SyncRecord] {
        [
            SyncFixtures.trip("t1", name: "Shared trip"),
            SyncFixtures.media("m1", trip: "t1"),
            SyncFixtures.memory("mem1", media: "m1", text: "his words")
        ]
    }

    /// Every device starts on day 0 on a build that reads format 1 (or, for
    /// nil, one from before device lists) and syncs; then his Mac, his
    /// iPhone and her Mac update to builds that read `macReads`,
    /// `phoneReads` and `herReads`, and sync again a minute later.
    private func start(macReads: Int?, phoneReads: Int?, herReads: Int?) throws {
        zone = InMemorySyncServer()
        hisMac = try FormatModelDevice(deviceID: Self.hisMacID, isOwner: true, reads: macReads.map { _ in 1 }, server: zone, records: library())
        hisPhone = try FormatModelDevice(deviceID: Self.hisPhoneID, isOwner: true, reads: phoneReads.map { _ in 1 }, server: zone)
        herMac = try FormatModelDevice(deviceID: Self.herMacID, isOwner: false, reads: herReads.map { _ in 1 }, server: zone)
        syncEveryone(at: 0)
        XCTAssertEqual(herMac.text(of: "mem1"), "his words")
        for (device, reads) in [(hisMac!, macReads), (hisPhone!, phoneReads), (herMac!, herReads)] where reads != device.formats?.reads {
            try device.relaunch(reads: reads)
        }
        syncEveryone(at: 60)
    }

    /// Each device syncs, his Mac and iPhone once more at the end, so each
    /// has seen what the others sent.
    private func syncEveryone(at seconds: Double) {
        hisMac.sync(at: seconds)
        hisPhone.sync(at: seconds + 1)
        herMac.sync(at: seconds + 2)
        hisMac.sync(at: seconds + 3)
        hisPhone.sync(at: seconds + 4)
    }

    /// Her Mac's entry in the device list as his Mac last fetched it.
    private func herEntryOnHisMac() -> SyncDeviceRegistration? {
        hisMac.formats?.devices.first { (entry: SyncDeviceRegistration) -> Bool in entry.deviceID == Self.herMacID }
    }

    /// The format a record in the zone was written in, or nil when it says
    /// none.
    private func stamp(_ type: SyncRecordType, _ id: String) -> Int? {
        let record: SyncRecord? = zone.records(of: type).first { (record: SyncRecord) -> Bool in
            record.fields[SyncSchema.idField]?.stringValue == id
        }
        return record?.fields[SyncSchema.formatField]?.intValue
    }

    private func zoneText(of memoryID: String) -> String? {
        let record: SyncRecord? = zone.records(of: .memory).first { (record: SyncRecord) -> Bool in
            record.fields[SyncSchema.idField]?.stringValue == memoryID
        }
        return record?["text"]?.stringValue
    }

    private func memory(_ id: String, text: String, at seconds: Double, author: String = SyncAccountMap.localAlias) -> SyncRecord {
        SyncFixtures.memory(id, media: "m1", text: text, author: author, at: seconds)
    }

    // MARK: Every device lists itself; records say their format

    func testEveryDeviceListsItselfAndEverySaveSaysItsFormat() throws {
        try start(macReads: 1, phoneReads: 1, herReads: 1)

        let names: [String] = [Self.hisMacID, Self.hisPhoneID, Self.herMacID].map { (id: String) -> String in "device-" + id }
        XCTAssertEqual(zone.deviceRecordNames, names.sorted())
        XCTAssertEqual(stamp(.memory, "mem1"), 1)
        XCTAssertEqual(stamp(.trip, "t1"), 1)
        XCTAssertEqual(herMac.text(of: "mem1"), "his words")
        XCTAssertEqual(hisPhone.text(of: "mem1"), "his words")
        for device in [hisMac!, hisPhone!, herMac!] {
            XCTAssertEqual(device.formats?.devices.count, 3, "every device sees the whole list")
            XCTAssertEqual(device.formats?.writeFormat(now: SyncFixtures.at(4)), 1)
        }
        // The stamp is the wire's: nothing of it reaches a library.
        XCTAssertNil(herMac.local.record(for: SyncRecordKey(.memory, "mem1"))?[SyncSchema.formatField])
    }

    func testNothingLeavesBeforeTheFirstWholeFetchAfterLaunch() throws {
        try start(macReads: 1, phoneReads: 1, herReads: 1)
        try hisMac.relaunch(reads: 1)
        hisMac.edit(memory("mem1", text: "written right after launch", at: 10))

        hisMac.driver.send(now: SyncFixtures.at(10))
        XCTAssertEqual(zoneText(of: "mem1"), "his words", "the zone may have moved on while the app was closed")
        XCTAssertEqual(hisMac.coordinator.pending.count, 1)

        hisMac.sync(at: 11)
        XCTAssertEqual(zoneText(of: "mem1"), "written right after launch")
    }

    /// A first fetch the app quit in the middle of: the zone is not all
    /// here, so nothing goes out, not even the new device's entry.
    func testANewDeviceSendsNothingBeforeItHasFetchedTheWholeZone() throws {
        try start(macReads: 1, phoneReads: 1, herReads: 1)
        let newMac = try FormatModelDevice(deviceID: "00000000-0000-4000-8000-00000000000d", isOwner: true, reads: 1, server: zone)
        newMac.driver.fetch(limit: 1)
        newMac.edit(SyncFixtures.trip("t2", name: "Made on the new Mac"))
        newMac.shareWhatIsHere()
        newMac.driver.send(now: SyncFixtures.at(100))
        XCTAssertEqual(zone.deviceRecordNames.count, 3)
        XCTAssertTrue(zone.records(of: .trip).allSatisfy { (trip: SyncRecord) -> Bool in trip["name"]?.stringValue != "Made on the new Mac" })

        try newMac.relaunch(reads: 1)
        newMac.sync(at: 200)
        XCTAssertEqual(zone.deviceRecordNames.count, 4)
        XCTAssertEqual(newMac.formats?.devices.count, 4)
        XCTAssertEqual(stamp(.trip, "t2"), 1)
    }

    // MARK: Criterion 1: an older device in use holds the zone back

    func testAnOlderDeviceInUseHoldsTheZoneAtTheFormatItReads() throws {
        try start(macReads: 2, phoneReads: 2, herReads: 1)

        hisMac.edit(memory("mem1", text: "his words, edited", at: 10))
        hisMac.sync(at: 10 * Self.day)

        XCTAssertEqual(stamp(.memory, "mem1"), 1, "her Mac synced in the last 30 days and reads only format 1")
        let decision: SyncFormatDecision? = hisMac.formats?.decision(now: SyncFixtures.at(10 * Self.day))
        XCTAssertEqual(decision?.heldBackBy.map(\.deviceID), [Self.herMacID])
        herMac.sync(at: 10 * Self.day + 1)
        XCTAssertEqual(herMac.text(of: "mem1"), "his words, edited")
        XCTAssertEqual(herMac.formats?.needsUpdate, false)
    }

    func testADeviceAwayForThirtyDaysNoLongerHoldsTheZoneBack() throws {
        try start(macReads: 2, phoneReads: 2, herReads: 1)

        hisMac.edit(memory("mem1", text: "a month later", at: 10))
        hisMac.sync(at: 31 * Self.day)

        XCTAssertEqual(stamp(.memory, "mem1"), 2, "her Mac has not synced for 31 days")
        XCTAssertEqual(hisMac.formats?.decision(now: SyncFixtures.at(31 * Self.day)).heldBackBy, [])
        hisPhone.sync(at: 31 * Self.day + 1)
        XCTAssertEqual(hisPhone.text(of: "mem1"), "a month later", "a build that reads format 2 takes it")
        XCTAssertEqual(hisPhone.formats?.writeFormat(now: SyncFixtures.at(31 * Self.day + 1)), 2)
    }

    // MARK: Criterion 1: an old device meeting a newer format stops

    /// Her Mac comes back after 31 days on its old build: it meets his
    /// format-2 words, stops, and keeps what she wrote while away. Her Mac
    /// stays stopped across a relaunch, although the engine's token has
    /// moved past the record it refused. Once updated, it fetches the zone
    /// again from its start, applies what it refused and sends what waited.
    func testAnOldDeviceMeetingANewerFormatStopsKeepsItsWritesAndCatchesUpOnceUpdated() throws {
        try start(macReads: 2, phoneReads: 2, herReads: 1)
        hisMac.edit(memory("mem1", text: "a month later", at: 10))
        hisMac.edit(memory("his-new", text: "new words of his", at: 11))
        hisMac.sync(at: 31 * Self.day)
        XCTAssertEqual(stamp(.memory, "mem1"), 2)
        XCTAssertEqual(stamp(.memory, "his-new"), 2)
        let entryBefore: SyncDeviceRegistration? = herEntryOnHisMac()
        XCTAssertNotNil(entryBefore)

        herMac.edit(memory("her-mem", text: "her words while away", at: 20))
        herMac.sync(at: 32 * Self.day)

        let formats: SyncDeviceRegistry = try XCTUnwrap(herMac.formats)
        XCTAssertTrue(formats.needsUpdate)
        XCTAssertFalse(formats.maySend)
        XCTAssertEqual(herMac.text(of: "mem1"), "his words", "a format it cannot read is never applied")
        XCTAssertNil(herMac.text(of: "his-new"))
        XCTAssertEqual(herMac.driver.lastArrivals, [], "nor announced")
        XCTAssertNil(zoneText(of: "her-mem"), "nothing leaves")
        XCTAssertEqual(herMac.coordinator.pending.count, 1, "what she wrote waits on her Mac")
        XCTAssertEqual(herMac.driver.token, zone.latestToken, "the engine's token moved past what it refused")
        hisMac.sync(at: 32 * Self.day + 1)
        XCTAssertEqual(herEntryOnHisMac(), entryBefore, "not even her entry is saved")

        try herMac.relaunch(reads: 1)
        herMac.sync(at: 33 * Self.day)
        XCTAssertEqual(herMac.formats?.needsUpdate, true, "still stopped after a relaunch")
        XCTAssertNil(zoneText(of: "her-mem"))
        XCTAssertEqual(herMac.coordinator.pending.count, 1)

        try herMac.relaunch(reads: 2)
        XCTAssertEqual(herMac.formats?.needsRefetch, true)
        herMac.sync(at: 34 * Self.day)

        XCTAssertEqual(herMac.text(of: "mem1"), "a month later", "fetched again from the zone's start")
        XCTAssertEqual(herMac.text(of: "his-new"), "new words of his")
        let announced: [String] = herMac.driver.lastArrivals.map(\.recordID)
        XCTAssertTrue(announced.contains("his-new"), "announced by the build that reads it")
        XCTAssertEqual(herMac.formats?.needsRefetch, false)
        XCTAssertEqual(zoneText(of: "her-mem"), "her words while away")
        XCTAssertEqual(stamp(.memory, "her-mem"), 2)
        XCTAssertTrue(herMac.coordinator.pending.isEmpty)
        hisMac.sync(at: 34 * Self.day + 1)
        XCTAssertEqual(hisMac.text(of: "her-mem"), "her words while away")
    }

    /// His Mac was offline for a month with an edit of its own, then sends
    /// it without fetching first, as an app that kept running does: the save
    /// meets his iPhone's format-2 copy. Nothing is merged, the edit stays
    /// queued, and once updated the Mac merges the two and sends the result.
    func testASaveThatMeetsANewerCopyKeepsTheChangeQueuedUntilTheUpdate() throws {
        try start(macReads: 1, phoneReads: 2, herReads: 2)
        hisMac.edit(memory("mem1", text: "edited on the Mac", at: 50))
        hisPhone.edit(memory("mem1", text: "edited on the iPhone", at: 60))
        hisPhone.sync(at: 31 * Self.day)
        XCTAssertEqual(stamp(.memory, "mem1"), 2)

        let merges: [SyncMergeResult] = hisMac.driver.send(now: SyncFixtures.at(32 * Self.day))

        XCTAssertEqual(merges, [], "nothing is merged with a copy it cannot read")
        XCTAssertEqual(hisMac.formats?.needsUpdate, true)
        XCTAssertEqual(zoneText(of: "mem1"), "edited on the iPhone")
        XCTAssertEqual(hisMac.coordinator.pending.count, 1)
        XCTAssertEqual(hisMac.text(of: "mem1"), "edited on the Mac")

        try hisMac.relaunch(reads: 2)
        hisMac.sync(at: 33 * Self.day)

        XCTAssertTrue(hisMac.coordinator.pending.isEmpty)
        XCTAssertEqual(stamp(.memory, "mem1"), 2)
        XCTAssertEqual(zoneText(of: "mem1"), hisMac.text(of: "mem1"), "merged once, and the result went out")
    }

    /// Her Mac is restored from a backup while the zone holds his words in
    /// a format its build cannot read. Refused, they look as if they had
    /// left the zone: the catch-up must not take them off her Mac, and waits
    /// for the update.
    func testARestoreThatMeetsANewerFormatTakesNothingOffUntilTheUpdate() throws {
        try start(macReads: 2, phoneReads: 2, herReads: 1)
        let backup: [SyncRecord] = Array(herMac.local.records.values)
        hisMac.edit(memory("mem1", text: "a month later", at: 10))
        hisMac.sync(at: 31 * Self.day)
        XCTAssertEqual(stamp(.memory, "mem1"), 2)

        try herMac.restore(backup: backup)
        herMac.driver.fetch()
        XCTAssertEqual(herMac.formats?.needsUpdate, true)
        XCTAssertFalse(herMac.coordinator.zoneIsComplete, "a refused record is not here")
        XCTAssertFalse(try herMac.finishCatchingUp())
        XCTAssertEqual(herMac.text(of: "mem1"), "his words", "kept as the backup had it")
        XCTAssertTrue(herMac.coordinator.state.isCatchingUpAfterRestore)
        XCTAssertTrue(herMac.coordinator.pending.isEmpty)

        try herMac.relaunch(reads: 2)
        // Updated, before the refused records are read again: an engine
        // fetch that ended marks the zone complete, which it is not yet.
        herMac.coordinator.zoneIsComplete = true
        XCTAssertFalse(herMac.coordinator.zoneIsComplete)
        XCTAssertFalse(try herMac.finishCatchingUp())
        XCTAssertEqual(herMac.text(of: "mem1"), "his words")

        herMac.driver.fetch()
        XCTAssertTrue(herMac.coordinator.zoneIsComplete)
        try herMac.finishCatchingUp()
        XCTAssertFalse(herMac.coordinator.state.isCatchingUpAfterRestore)
        XCTAssertEqual(herMac.text(of: "mem1"), "a month later")
    }

    /// A Mac that comes back after a month still writes the zone's format:
    /// its entry listing it as in use again does not take the zone back.
    func testTheZoneFormatNeverGoesDown() throws {
        try start(macReads: 2, phoneReads: 2, herReads: 1)
        hisMac.edit(memory("mem1", text: "a month later", at: 10))
        hisMac.sync(at: 31 * Self.day)
        herMac.sync(at: 32 * Self.day)
        try herMac.relaunch(reads: 1)
        herMac.sync(at: 33 * Self.day)

        hisMac.edit(memory("mem1", text: "later still", at: 11))
        hisMac.sync(at: 34 * Self.day)
        XCTAssertEqual(stamp(.memory, "mem1"), 2)
    }

    // MARK: The device list a fetch from the token would not bring

    /// His Mac synced on a build from before device lists, which skipped
    /// the entries. The first launch of a build with them reads the whole
    /// list before sending: from its token alone it would never see her
    /// Mac, and would write a format her Mac cannot read.
    func testTheFirstBuildWithDeviceListsReadsTheWholeListBeforeSending() throws {
        try start(macReads: nil, phoneReads: 2, herReads: 1)
        XCTAssertNil(stamp(.memory, "mem1"), "a build from before device lists sends no stamp")
        XCTAssertEqual(zone.deviceRecordNames.count, 2, "nor lists itself")

        try hisMac.relaunch(reads: 2)
        XCTAssertEqual(hisMac.formats?.needsDeviceList, true)
        hisMac.edit(memory("mem1", text: "on the newer build", at: 10))
        hisMac.sync(at: 5 * Self.day)

        XCTAssertEqual(hisMac.formats?.needsDeviceList, false)
        XCTAssertEqual(hisMac.formats?.devices.map(\.deviceID).sorted(), [Self.hisMacID, Self.hisPhoneID, Self.herMacID].sorted())
        XCTAssertEqual(stamp(.memory, "mem1"), 1, "held back by her Mac")
        XCTAssertEqual(zoneText(of: "mem1"), "on the newer build")
    }

    /// The device list file was lost (or never written): the next launch
    /// reads the list again before it sends anything.
    func testALostDeviceListIsReadAgainBeforeSending() throws {
        try start(macReads: 2, phoneReads: 2, herReads: 1)
        let file: URL = try SyncStateStore(folder: hisMac.folder).deviceListFile
        try hisMac.coordinator.flush()
        try FileManager.default.removeItem(at: file)
        try hisMac.relaunch(reads: 2)

        hisMac.edit(memory("mem1", text: "after the file was lost", at: 10))
        hisMac.driver.fetch()
        XCTAssertEqual(hisMac.formats?.devices.count, 3)
        hisMac.driver.send(now: SyncFixtures.at(5 * Self.day))
        XCTAssertEqual(stamp(.memory, "mem1"), 1, "her Mac is in use and still holds the zone back")
    }
}
