import Foundation
import XCTest
@testable import MomentsCore

// The sync format and the device list (SyncFormat.swift,
// SyncDeviceRegistry.swift): which format a device writes, when it stops,
// and what it remembers between launches. All devices are synthetic.

final class SyncFormatGateTests: XCTestCase {
    private let now = SyncFixtures.at(100 * 24 * 3600)

    private func device(_ id: String, reads: Int, writes: Int = 1, daysAgo: Double = 1) -> SyncDeviceRegistration {
        SyncDeviceRegistration(
            deviceID: id, platform: "iOS", appVersion: "0.0.0 (1)",
            reads: reads, writes: writes, lastSeen: now.addingTimeInterval(-daysAgo * 24 * 3600)
        )
    }

    private func decide(reads: Int, oldestWritable: Int = 1, _ devices: [SyncDeviceRegistration], seen: Int = 1) -> SyncFormatDecision {
        SyncFormatGate.decide(
            reads: reads, oldestWritable: oldestWritable, ownDeviceID: "me",
            devices: devices, highestFormatSeen: seen, now: now
        )
    }

    func testAloneInAZoneAFirstFormatBuildWritesTheFirstFormat() {
        let decision: SyncFormatDecision = decide(reads: 1, [])
        XCTAssertEqual(decision.writeFormat, 1)
        XCTAssertEqual(decision.zoneFormat, 1)
        XCTAssertFalse(decision.needsUpdate)
    }

    /// Format 2: what ``SourceNotes`` writes. Nothing here writes format 1.
    func testThisBuildIsTheSecondFormat() {
        XCTAssertEqual(SyncFormat.current, 2)
        XCTAssertEqual(SyncFormat.oldestWritable, 2)
    }

    func testANewerBuildKeepsWritingTheOldFormatWhileAnOlderDeviceIsInUse() {
        let decision: SyncFormatDecision = decide(reads: 2, [device("her-phone", reads: 1, daysAgo: 29)])
        XCTAssertEqual(decision.writeFormat, 1)
        XCTAssertEqual(decision.heldBackBy.map(\.deviceID), ["her-phone"])
    }

    func testAnOlderDeviceAwayForThirtyDaysNoLongerHoldsTheZoneBack() {
        let decision: SyncFormatDecision = decide(reads: 2, [device("her-phone", reads: 1, daysAgo: 30)])
        XCTAssertEqual(decision.writeFormat, 2)
        XCTAssertEqual(decision.heldBackBy, [])
    }

    func testOnceEveryDeviceInUseReadsItTheNewFormatIsWritten() {
        let devices: [SyncDeviceRegistration] = [
            device("his-mac", reads: 2), device("her-mac", reads: 2, daysAgo: 3), device("her-phone", reads: 3)
        ]
        XCTAssertEqual(decide(reads: 2, devices).writeFormat, 2)
        XCTAssertEqual(decide(reads: 3, devices).writeFormat, 2, "the lowest reader in use decides")
    }

    func testADeviceThatMetANewerFormatMustBeUpdated() {
        let byEntry: SyncFormatDecision = decide(reads: 1, [device("his-phone", reads: 2, writes: 2)])
        XCTAssertTrue(byEntry.needsUpdate)
        XCTAssertNil(byEntry.writeFormat)
        XCTAssertEqual(byEntry.zoneFormat, 2)

        let byRecord: SyncFormatDecision = decide(reads: 1, [], seen: 2)
        XCTAssertTrue(byRecord.needsUpdate)
    }

    func testTheZoneFormatNeverGoesDown() {
        // The device that moved the zone on has not synced for months, and
        // an old device came back: records of the newer format are still
        // there, so the zone stays on it and the old device must update.
        let devices: [SyncDeviceRegistration] = [
            device("his-old-phone", reads: 2, writes: 2, daysAgo: 90),
            device("her-mac", reads: 1, daysAgo: 0)
        ]
        let newer: SyncFormatDecision = decide(reads: 2, devices)
        XCTAssertEqual(newer.writeFormat, 2)
        XCTAssertEqual(newer.zoneFormat, 2)
        XCTAssertTrue(decide(reads: 1, devices).needsUpdate)
    }

    func testThisDevicesOwnOlderEntryDoesNotHoldItBack() {
        let own = SyncDeviceRegistration(
            deviceID: "me", platform: "macOS", appVersion: "old", reads: 1, writes: 1, lastSeen: now
        )
        XCTAssertEqual(decide(reads: 2, [own]).writeFormat, 2)
    }

    func testABuildThatCannotWriteAnOldFormatAnyMoreMovesTheZoneOn() {
        let devices: [SyncDeviceRegistration] = [device("her-phone", reads: 1), device("her-mac", reads: 2)]
        let decision: SyncFormatDecision = decide(reads: 3, oldestWritable: 2, devices)
        XCTAssertEqual(decision.writeFormat, 2)
        // Her Mac keeps the zone below 3; her phone is left behind, not
        // holding anyone back.
        XCTAssertEqual(decision.heldBackBy.map(\.deviceID), ["her-mac"])
    }

    func testADeviceWhoseClockRunsAheadCountsAsInUse() {
        XCTAssertEqual(decide(reads: 2, [device("her-phone", reads: 1, daysAgo: -2)]).writeFormat, 1)
    }

    func testARecordWithoutAFormatIsTheFirstFormat() {
        var record = SyncRecord(type: .trip, id: "t1", fields: ["name": .string("Synthetic trip")])
        XCTAssertEqual(SyncFormat.format(of: record), 1)
        record = SyncFormat.stamped(record, format: 2)
        XCTAssertEqual(record[SyncSchema.formatField], .int(2))
        XCTAssertEqual(SyncFormat.format(of: record), 2)
    }

    func testTheStampStaysOnTheWire() {
        // Like the Moments ID field, the stamp never reaches a local record
        // or a merge base: reading a record drops fields the schema does not
        // list.
        let wire: SyncRecord = SyncFormat.stamped(SyncFixtures.trip("t1"), format: 1)
        let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount)
        XCTAssertNil(accounts.fromWire(wire)[SyncSchema.formatField])
        for type in SyncRecordType.allCases {
            XCTAssertNil(type.spec.field(SyncSchema.formatField), "\(type) must not list the stamp as a field")
            XCTAssertNil(type.spec.field(SyncSchema.idField))
        }
    }
}

final class SyncDeviceRegistrationTests: XCTestCase {
    func testAnEntryRoundTripsThroughItsRecord() throws {
        let entry = SyncDeviceRegistration(
            deviceID: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0", platform: "iOS", appVersion: "0.11.0 (400)",
            reads: 2, writes: 1, lastSeen: SyncFixtures.at(0.0004)
        )
        XCTAssertEqual(entry.recordName, "device-0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0")
        XCTAssertTrue(SyncRecordName.isSafe(entry.recordName))
        let read = try XCTUnwrap(SyncDeviceRegistration(recordName: entry.recordName, fields: entry.fields))
        XCTAssertEqual(read, entry)
        XCTAssertEqual(read.lastSeen, SyncFixtures.at(0), "dates are kept to the millisecond, as CloudKit does")
    }

    func testTheEntryHasExactlyTheFieldsTheSchemaLists() {
        let entry = SyncDeviceRegistration(deviceID: "d", platform: "macOS", appVersion: "v", reads: 1, writes: 1, lastSeen: SyncFixtures.t0)
        XCTAssertEqual(Set(entry.fields.keys), Set(SyncSchema.deviceFields.map(\.name)))
        for field in SyncSchema.deviceFields {
            XCTAssertEqual(entry.fields[field.name]?.kind, field.kind, field.name)
        }
    }

    func testAnythingButAWholeEntryIsIgnored() {
        let whole: [String: SyncValue] = SyncDeviceRegistration(
            deviceID: "d", platform: "macOS", appVersion: "v", reads: 1, writes: 1, lastSeen: SyncFixtures.t0
        ).fields
        XCTAssertNotNil(SyncDeviceRegistration(recordName: "device-d", fields: whole))
        XCTAssertNil(SyncDeviceRegistration(recordName: "Trip-d", fields: whole))
        XCTAssertNil(SyncDeviceRegistration(recordName: "device-", fields: whole))
        for name in whole.keys {
            var missing = whole
            missing[name] = nil
            XCTAssertNil(SyncDeviceRegistration(recordName: "device-d", fields: missing), name)
        }
        var mistyped = whole
        mistyped["reads"] = .string("2")
        XCTAssertNil(SyncDeviceRegistration(recordName: "device-d", fields: mistyped))
        var zero = whole
        zero["writes"] = .int(0)
        XCTAssertNil(SyncDeviceRegistration(recordName: "device-d", fields: zero))
    }

    func testTheDeviceIDIsMadeOnceAndKept() throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file: URL = folder.appendingPathComponent("device-id")
        let first: String = try SyncDeviceIdentity.load(file: file)
        XCTAssertNotNil(UUID(uuidString: first))
        XCTAssertEqual(try SyncDeviceIdentity.load(file: file), first)

        try Data("not an id".utf8).write(to: file)
        let remade: String = try SyncDeviceIdentity.load(file: file)
        XCTAssertNotEqual(remade, first)
        XCTAssertNotNil(UUID(uuidString: remade))
    }

    func testADeviceIDFileThatCannotBeReadIsNotReplaced() throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Something that is there but cannot be read as a file.
        let file: URL = folder.appendingPathComponent("device-id")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        XCTAssertThrowsError(try SyncDeviceIdentity.load(file: file))
        var isFolder: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder))
        XCTAssertTrue(isFolder.boolValue, "left as it was")
    }
}

final class SyncDeviceRegistryTests: XCTestCase {
    private var folder: URL!
    private let now = SyncFixtures.at(100 * 24 * 3600)

    override func setUp() {
        super.setUp()
        folder = SyncFixtures.temporaryFolder()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private var file: URL { folder.appendingPathComponent("devices.json") }

    private func makeRegistry(reads: Int = 1, version: String = "0.11.0 (400)", deviceID: String = "this-mac") -> SyncDeviceRegistry {
        SyncDeviceRegistry(file: file, deviceID: deviceID, platform: "macOS", appVersion: version, reads: reads, oldestWritable: 1)
    }

    private func entry(_ id: String, reads: Int, writes: Int = 1, at date: Date) -> SyncDeviceRegistration {
        SyncDeviceRegistration(deviceID: id, platform: "iOS", appVersion: "0.12.0 (500)", reads: reads, writes: writes, lastSeen: date)
    }

    private func fetch(_ entry: SyncDeviceRegistration, into registry: SyncDeviceRegistry, systemFields: Data? = nil, modifiedAt: Date? = nil) {
        registry.fetchedDevice(recordName: entry.recordName, fields: entry.fields, systemFields: systemFields, modifiedAt: modifiedAt)
    }

    /// A listing of the whole zone that could not read every record: only
    /// what the device list or refused records need keeps it from counting
    /// as a read from the zone's start.
    func testAListingThatMissedRecordsCountsOnlyWhatTheDeviceListNeeds() throws {
        let registry: SyncDeviceRegistry = makeRegistry()
        let device = SyncDeviceRegistry.ListedRecord(recordName: "device-other", recordType: SyncSchema.deviceRecordType, format: 1)
        let old = SyncDeviceRegistry.ListedRecord(recordName: "memory-a", recordType: "Memory", format: 1)
        let newer = SyncDeviceRegistry.ListedRecord(recordName: "memory-b", recordType: "Memory", format: 2)
        let present: Set<String> = ["device-other", "memory-a", "memory-b", "trip-c", "device-unlisted"]
        let listed: [SyncDeviceRegistry.ListedRecord] = [device, old, newer]

        XCTAssertEqual(registry.missedByListing(present: present, listed: listed, failed: ["memory-a", "memory-b"]), 1,
                       "library records are left to the engine; an entry named but not listed counts")
        XCTAssertEqual(registry.missedByListing(present: present, listed: listed, failed: ["device-other"]), 2)
        XCTAssertEqual(registry.missedByListing(present: ["memory-a"], listed: [old], failed: ["gone-meanwhile"]), 0)

        XCTAssertFalse(registry.admits(format: 2))
        try registry.flush()
        let updated: SyncDeviceRegistry = makeRegistry(reads: 2)
        XCTAssertTrue(updated.hasRefusedRecords)
        XCTAssertEqual(updated.missedByListing(present: present, listed: listed, failed: ["memory-a"]), 2,
                       "while refused records wait: anything not listed counts, a format-1 record does not")
        XCTAssertEqual(updated.missedByListing(present: present, listed: listed, failed: ["memory-b"]), 3)
    }

    func testNothingGoesOutBeforeTheFirstFetchSinceLaunch() throws {
        let registry: SyncDeviceRegistry = makeRegistry()
        registry.fetchFromStartCompleted()
        XCTAssertTrue(registry.maySend)
        try registry.flush()

        let relaunched: SyncDeviceRegistry = makeRegistry()
        XCTAssertFalse(relaunched.needsDeviceList)
        XCTAssertFalse(relaunched.needsRefetch)
        XCTAssertFalse(relaunched.maySend)
        XCTAssertNil(relaunched.writeFormat(now: now))
        XCTAssertNil(relaunched.registrationToSend(now: now))
        relaunched.fetchCompleted()
        XCTAssertTrue(relaunched.maySend)
        XCTAssertEqual(relaunched.writeFormat(now: now), 1)
    }

    func testAFirstLaunchFetchesTheWholeDeviceList() throws {
        // Also the first launch after a build from before device lists: it
        // skipped the other devices' entries, and a fetch from its change
        // token would not bring them again.
        let registry: SyncDeviceRegistry = makeRegistry()
        XCTAssertTrue(registry.needsDeviceList)
        XCTAssertFalse(registry.needsRefetch, "the device list alone will do")
        registry.fetchCompleted()
        XCTAssertFalse(registry.maySend, "the device list may be missing devices")
        XCTAssertNil(registry.writeFormat(now: now))

        fetch(entry("her-phone", reads: 1, at: now), into: registry, modifiedAt: now)
        registry.deviceListFetched()
        XCTAssertFalse(registry.needsDeviceList)
        XCTAssertTrue(registry.maySend)
        try registry.flush()
        XCTAssertFalse(makeRegistry().needsDeviceList, "once per file")
    }

    func testAFirstFetchFromTheZonesStartBringsTheDeviceListToo() {
        let registry: SyncDeviceRegistry = makeRegistry()
        registry.fetchFromStartCompleted()
        XCTAssertFalse(registry.needsDeviceList)
        XCTAssertTrue(registry.maySend)
    }

    func testAnUpdatedBuildFetchesTheRecordsItRefusedAgain() throws {
        // The old build refused a record, and its change token may have
        // moved past it all the same.
        let old: SyncDeviceRegistry = makeRegistry()
        old.fetchFromStartCompleted()
        XCTAssertFalse(old.admits(SyncFormat.stamped(SyncFixtures.trip("t2"), format: 2)))
        XCTAssertFalse(old.needsRefetch, "it cannot read them anyway")
        try old.flush()
        XCTAssertFalse(makeRegistry().needsRefetch)

        let updated: SyncDeviceRegistry = makeRegistry(reads: 2, version: "0.12.0 (500)")
        XCTAssertTrue(updated.needsRefetch)
        XCTAssertFalse(updated.needsDeviceList)
        updated.fetchCompleted()
        updated.deviceListFetched()
        XCTAssertFalse(updated.maySend, "not before the refused records are in")
        XCTAssertTrue(updated.admits(SyncFormat.stamped(SyncFixtures.trip("t2"), format: 2)))
        updated.fetchFromStartCompleted()
        XCTAssertFalse(updated.needsRefetch)
        XCTAssertTrue(updated.maySend)
        try updated.flush()
        XCTAssertFalse(makeRegistry(reads: 2, version: "0.12.0 (500)").needsRefetch)
    }

    func testAFetchFromStartThatMeetsAnEvenNewerFormatKeepsTheMark() throws {
        let old: SyncDeviceRegistry = makeRegistry()
        old.fetchFromStartCompleted()
        XCTAssertFalse(old.admits(format: 2))
        try old.flush()

        let updated: SyncDeviceRegistry = makeRegistry(reads: 2)
        XCTAssertTrue(updated.needsRefetch)
        XCTAssertFalse(updated.admits(format: 3))
        updated.fetchFromStartCompleted()
        XCTAssertTrue(updated.needsUpdate)
        XCTAssertFalse(updated.maySend)
        try updated.flush()

        let newest: SyncDeviceRegistry = makeRegistry(reads: 3)
        XCTAssertTrue(newest.needsRefetch, "the records refused are still to come")
    }

    func testOtherDevicesCountFromTheServersDateNotTheirClock() {
        let registry: SyncDeviceRegistry = makeRegistry(reads: 2)
        // Her phone's clock is a year ahead, but the server last saw it 31
        // days ago: it no longer holds the zone back.
        let ahead: SyncDeviceRegistration = entry("her-phone", reads: 1, at: now.addingTimeInterval(365 * 24 * 3600))
        fetch(ahead, into: registry, modifiedAt: now.addingTimeInterval(-31 * 24 * 3600))
        // Her Mac's clock is two months behind, but the server saw it
        // yesterday: it is in use.
        let behind: SyncDeviceRegistration = entry("her-mac", reads: 1, at: now.addingTimeInterval(-60 * 24 * 3600))
        fetch(behind, into: registry, modifiedAt: now.addingTimeInterval(-24 * 3600))
        registry.fetchFromStartCompleted()
        XCTAssertEqual(registry.decision(now: now).heldBackBy.map(\.deviceID), ["her-mac"])
        XCTAssertEqual(registry.writeFormat(now: now), 1)
        XCTAssertEqual(registry.writeFormat(now: now.addingTimeInterval(30 * 24 * 3600)), 2)
    }

    func testACopyOfAnotherDevicesFileDoesNotTakeOverItsEntry() throws {
        let original: SyncDeviceRegistry = makeRegistry()
        original.fetchFromStartCompleted()
        let sent = try XCTUnwrap(original.registrationToSend(now: now))
        original.didSendRegistration(sent.entry, systemFields: Data("tag-1".utf8))
        try original.flush()

        // A restored phone or a migrated Mac: same file, its own new ID.
        let restored: SyncDeviceRegistry = makeRegistry(deviceID: "restored-mac")
        restored.fetchCompleted()
        let own = try XCTUnwrap(restored.registrationToSend(now: now))
        XCTAssertEqual(own.entry.deviceID, "restored-mac")
        XCTAssertNil(own.systemFields, "not the other device's bookkeeping")
        XCTAssertEqual(restored.devices.map(\.deviceID), ["this-mac"], "the original is another device now")
    }

    func testARecordInANewerFormatIsRefusedAndStopsTheDevice() throws {
        let registry: SyncDeviceRegistry = makeRegistry()
        registry.fetchFromStartCompleted()
        XCTAssertTrue(registry.admits(SyncFixtures.trip("old")), "no stamp: the first format")
        XCTAssertTrue(registry.admits(SyncFormat.stamped(SyncFixtures.trip("t1"), format: 1)))
        XCTAssertFalse(registry.needsUpdate)

        XCTAssertFalse(registry.admits(SyncFormat.stamped(SyncFixtures.trip("t2"), format: 2)))
        XCTAssertTrue(registry.needsUpdate)
        XCTAssertFalse(registry.maySend)
        XCTAssertNil(registry.writeFormat(now: now))
        XCTAssertNil(registry.registrationToSend(now: now), "a stopped device lists nothing either")
        XCTAssertTrue(registry.admits(SyncFixtures.trip("t3")), "an older record is still readable")
        XCTAssertTrue(registry.needsUpdate, "but the device stays stopped")

        // Still stopped after a relaunch of the same build, before any fetch.
        try registry.flush()
        let relaunched: SyncDeviceRegistry = makeRegistry()
        XCTAssertTrue(relaunched.needsUpdate)
        relaunched.fetchCompleted()
        XCTAssertFalse(relaunched.maySend)

        // The updated build reads it and goes on.
        let updated: SyncDeviceRegistry = makeRegistry(reads: 2, version: "0.12.0 (500)")
        XCTAssertFalse(updated.needsUpdate)
        XCTAssertEqual(updated.highestFormatSeen, 2)
        updated.fetchFromStartCompleted()
        XCTAssertEqual(updated.writeFormat(now: now), 2)
    }

    func testAnEntryWritingANewerFormatStopsTheDevice() {
        let registry: SyncDeviceRegistry = makeRegistry()
        fetch(entry("his-phone", reads: 2, writes: 2, at: now), into: registry)
        XCTAssertTrue(registry.needsUpdate)
        XCTAssertEqual(registry.zoneFormat, 2)
    }

    func testTheDeviceListAndTheFormatSeenSurviveARelaunch() throws {
        let registry: SyncDeviceRegistry = makeRegistry(reads: 2)
        fetch(entry("her-phone", reads: 1, at: now), into: registry)
        registry.fetchFromStartCompleted()
        try registry.flush()

        let relaunched: SyncDeviceRegistry = makeRegistry(reads: 2)
        XCTAssertEqual(relaunched.devices.map(\.deviceID), ["her-phone"])
        relaunched.fetchCompleted()
        XCTAssertEqual(relaunched.writeFormat(now: now), 1, "her phone is still in use")
        XCTAssertEqual(relaunched.writeFormat(now: now.addingTimeInterval(31 * 24 * 3600)), 2)
    }

    func testANewerEntryFromTheSameDeviceReplacesTheOlder() {
        let registry: SyncDeviceRegistry = makeRegistry(reads: 2)
        fetch(entry("her-phone", reads: 1, at: now), into: registry)
        fetch(entry("her-phone", reads: 2, at: now), into: registry)
        registry.fetchFromStartCompleted()
        XCTAssertEqual(registry.devices.count, 1)
        XCTAssertEqual(registry.writeFormat(now: now), 2)
    }

    func testAMalformedEntryIsIgnored() {
        let registry: SyncDeviceRegistry = makeRegistry()
        var fields: [String: SyncValue] = entry("broken", reads: 9, writes: 9, at: now).fields
        fields["lastSeenAt"] = nil
        registry.fetchedDevice(recordName: "device-broken", fields: fields, systemFields: nil, modifiedAt: nil)
        XCTAssertEqual(registry.devices, [])
        XCTAssertFalse(registry.needsUpdate)
    }

    func testTheOwnEntryIsListedOnceADayAndWhenTheBuildChanges() throws {
        let registry: SyncDeviceRegistry = makeRegistry()
        registry.fetchFromStartCompleted()
        let first = try XCTUnwrap(registry.registrationToSend(now: now))
        XCTAssertEqual(first.entry.deviceID, "this-mac")
        XCTAssertEqual(first.entry.platform, "macOS")
        XCTAssertEqual(first.entry.reads, 1)
        XCTAssertEqual(first.entry.writes, 1)
        XCTAssertEqual(first.entry.lastSeen, now)
        XCTAssertNil(first.systemFields, "the zone has none yet")

        registry.didSendRegistration(first.entry, systemFields: Data("tag-1".utf8))
        XCTAssertNil(registry.registrationToSend(now: now.addingTimeInterval(23 * 3600)))
        let daily = try XCTUnwrap(registry.registrationToSend(now: now.addingTimeInterval(24 * 3600)))
        XCTAssertEqual(daily.systemFields, Data("tag-1".utf8), "the next save quotes the last one")
        XCTAssertEqual(registry.devices.map(\.deviceID), ["this-mac"], "its own entry is in the list")

        try registry.flush()
        let updated: SyncDeviceRegistry = makeRegistry(version: "0.11.1 (410)")
        updated.fetchCompleted()
        let afterUpdate = try XCTUnwrap(updated.registrationToSend(now: now.addingTimeInterval(60)))
        XCTAssertEqual(afterUpdate.entry.appVersion, "0.11.1 (410)")
    }

    func testTheOwnEntryIsListedAgainWhenItsFormatMovesOn() throws {
        let registry: SyncDeviceRegistry = makeRegistry(reads: 2)
        fetch(entry("her-phone", reads: 1, at: now), into: registry)
        registry.fetchFromStartCompleted()
        let first = try XCTUnwrap(registry.registrationToSend(now: now))
        XCTAssertEqual(first.entry.writes, 1)
        registry.didSendRegistration(first.entry, systemFields: nil)

        fetch(entry("her-phone", reads: 2, at: now.addingTimeInterval(60)), into: registry)
        let moved = try XCTUnwrap(registry.registrationToSend(now: now.addingTimeInterval(120)))
        XCTAssertEqual(moved.entry.writes, 2, "the others see the zone has moved on")
    }

    func testTheEchoOfItsOwnEntryKeepsTheServersBookkeeping() throws {
        let registry: SyncDeviceRegistry = makeRegistry()
        registry.fetchFromStartCompleted()
        let first = try XCTUnwrap(registry.registrationToSend(now: now))
        registry.didSendRegistration(first.entry, systemFields: Data("tag-1".utf8))
        fetch(first.entry, into: registry, systemFields: Data("tag-2".utf8))
        let next = try XCTUnwrap(registry.registrationToSend(now: now.addingTimeInterval(25 * 3600)))
        XCTAssertEqual(next.systemFields, Data("tag-2".utf8))
    }

    func testAConflictOrALostEntryIsListedAgain() throws {
        let registry: SyncDeviceRegistry = makeRegistry()
        registry.fetchFromStartCompleted()
        let first = try XCTUnwrap(registry.registrationToSend(now: now))
        registry.didSendRegistration(first.entry, systemFields: Data("tag-1".utf8))

        registry.registrationConflicted(serverSystemFields: Data("tag-9".utf8))
        let retry = try XCTUnwrap(registry.registrationToSend(now: now.addingTimeInterval(1)))
        XCTAssertEqual(retry.systemFields, Data("tag-9".utf8))
        registry.didSendRegistration(retry.entry, systemFields: Data("tag-10".utf8))

        registry.registrationIsGone()
        let afresh = try XCTUnwrap(registry.registrationToSend(now: now.addingTimeInterval(2)))
        XCTAssertNil(afresh.systemFields)
    }

    func testAMissingOrUnreadableFileStartsAfresh() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: file)
        let registry: SyncDeviceRegistry = makeRegistry()
        XCTAssertEqual(registry.devices, [])
        XCTAssertEqual(registry.highestFormatSeen, 1)
        XCTAssertTrue(registry.needsDeviceList, "which brings the device list again")
        registry.fetchCompleted()
        XCTAssertFalse(registry.maySend)
    }

    func testAFileWrittenBeforeAFieldWasAddedStillReads() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let older: String = #"{"devices":{"her-phone":{"appVersion":"0.11.0 (400)","deviceID":"her-phone","lastSeen":1700000000,"platform":"iOS","reads":1,"writes":1}},"highestFormatSeen":1}"#
        try Data(older.utf8).write(to: file)
        let registry: SyncDeviceRegistry = makeRegistry()
        XCTAssertEqual(registry.devices.map(\.deviceID), ["her-phone"])
        XCTAssertTrue(registry.needsDeviceList, "a field it lacks takes its starting value")
    }

    func testNothingIsWrittenWhenNothingChanged() throws {
        let registry: SyncDeviceRegistry = makeRegistry()
        try registry.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(registry.admits(SyncFixtures.trip("t1")))
        try registry.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
