import Foundation
import XCTest
@testable import MomentsCore

/// A device updated to a version that reads more fields: each zone is read
/// once more, and a save leaves alone what was not read here. All records
/// are synthetic.
final class UnreadFieldsTests: XCTestCase {
    /// Stands in for a field a newer version adds.
    private static let newField = "perceptualHash"
    private static let key = SyncRecordKey(.mediaItem, "m1")
    private static let older: [String: String] = ["MediaItem": "before", "Trip": "same"]
    private static let newer: [String: String] = ["MediaItem": "after", "Trip": "same"]

    private var zone: InMemorySyncServer!
    private var his: Device!
    private var hers: Device!

    private final class Device {
        let local: InMemorySyncLocalStore
        let server: InMemorySyncServer
        let isOwner: Bool
        let space: SyncSpace
        let folder: URL = SyncFixtures.temporaryFolder()
        private(set) var coordinator: SyncCoordinator!
        private(set) var driver: InMemorySyncDriver!

        init(isOwner: Bool, space: SyncSpace, server: InMemorySyncServer, records: [SyncRecord] = [], older: Bool) throws {
            self.isOwner = isOwner
            self.space = space
            self.server = server
            local = InMemorySyncLocalStore(records)
            try launch(older: older)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        /// Opens the app, maybe after an update. `watched` false: a version
        /// that does not note what it understands.
        func launch(older: Bool, watched: Bool = true) throws {
            let token: Int = driver?.token ?? 0
            try coordinator?.flush()
            let state = try SyncStateStore(folder: folder)
            // The own zone is between two devices of one person.
            let me: String = isOwner || space == .own ? SyncFixtures.ownerAccount : SyncFixtures.partnerAccount
            let partner: String = me == SyncFixtures.ownerAccount ? SyncFixtures.partnerAccount : SyncFixtures.ownerAccount
            coordinator = SyncCoordinator(
                accounts: SyncAccountMap(currentAccountID: me, partnerAccountID: partner), state: state,
                database: isOwner || space == .own ? .privateDatabase : .sharedDatabase, space: space, local: local
            )
            coordinator.formats = SyncDeviceRegistry(
                file: state.deviceListFile, deviceID: isOwner ? "his" : "hers", platform: "macOS", appVersion: older ? "1" : "2",
                understands: watched ? (older ? UnreadFieldsTests.older : UnreadFieldsTests.newer) : nil
            )
            driver = InMemorySyncDriver(coordinator: coordinator, server: server, token: token, receive: { (record: SyncRecord, _: String) -> SyncRecord in
                var read = record
                if older {
                    read.fields[UnreadFieldsTests.newField] = nil
                    read.fields["sealedUntilBothWritten"] = nil
                }
                return read
            })
        }

        var photo: SyncRecord { local.record(for: UnreadFieldsTests.key)! }

        func edit(_ field: String, _ value: SyncValue?, at seconds: Double, of key: SyncRecordKey = UnreadFieldsTests.key) {
            var record: SyncRecord = local.record(for: key)!
            record.fields[field] = value
            record["updatedAt"] = .date(SyncFixtures.at(seconds))
            local.write(record)
            coordinator.localRecordChanged(record.key)
        }

        func sync() {
            driver.fetch()
            let records: [SyncRecord] = Array(local.records.values)
            coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: records))
            driver.send(now: SyncFixtures.at(1_000))
        }
    }

    /// His photo has the new field; her device, on the older version, got the
    /// photo without it.
    private func start(in space: SyncSpace = .shared) throws {
        zone = InMemorySyncServer()
        his = try Device(isOwner: true, space: space, server: zone, records: [SyncFixtures.trip("t1"), SyncFixtures.media("m1", trip: "t1")], older: false)
        hers = try Device(isOwner: false, space: space, server: zone, older: true)
        his.sync()
        hers.sync()
        his.edit(Self.newField, .string("new"), at: 60)
        his.sync()
        hers.sync()
        XCTAssertNil(hers.photo[Self.newField], "the older version skips it")
        XCTAssertEqual(onServer?[Self.newField], .string("new"))
    }

    private var onServer: SyncRecord? {
        zone.record(type: .mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: "m1"))
    }

    // MARK: After the update

    func testWhatTheOlderVersionSkippedArrivesAfterTheUpdateAndSurvivesAnEdit() throws {
        for space in [SyncSpace.shared, .own] {
            try start(in: space)
            try hers.launch(older: false)
            hers.edit("timeZoneIdentifier", .string("Etc/GMT-1"), at: 70)
            hers.sync()
            his.sync()
            for record in [hers.photo, his.photo, try XCTUnwrap(onServer)] {
                XCTAssertEqual(record[Self.newField], .string("new"), "\(space)")
                XCTAssertEqual(record["timeZoneIdentifier"], .string("Etc/GMT-1"), "\(space)")
            }
            XCTAssertNotNil(hers.local.record(for: SyncRecordKey(.trip, "t1")), "nothing is taken out by reading again")
        }
    }

    /// The guard on its own, without the read after the update.
    func testASaveNeverEmptiesAFieldThisDeviceNeverRead() throws {
        try start()
        try hers.launch(older: false, watched: false)
        hers.edit("timeZoneIdentifier", .string("Etc/GMT-1"), at: 70)
        hers.sync()
        XCTAssertEqual(onServer?[Self.newField], .string("new"))
        XCTAssertEqual(onServer?["timeZoneIdentifier"], .string("Etc/GMT-1"))
        his.sync()
        XCTAssertEqual(his.photo[Self.newField], .string("new"))
    }

    func testAFieldEmptiedOnPurposeGoesOutAsEmpty() throws {
        try start()
        try hers.launch(older: false)
        hers.sync()
        XCTAssertEqual(hers.photo[Self.newField], .string("new"))
        hers.edit(Self.newField, nil, at: 80)
        hers.sync()
        XCTAssertNil(onServer?[Self.newField])
        his.sync()
        XCTAssertNil(his.photo[Self.newField])
    }

    func testAFieldFilledInHereAfterTheUpdateMeetsTheValueInTheZone() throws {
        try start()
        try hers.launch(older: false)
        // Her clock is behind: his value is the later one and stays.
        hers.edit(Self.newField, .string("hers"), at: 50)
        hers.sync()
        XCTAssertEqual(onServer?[Self.newField], .string("new"))
        XCTAssertEqual(hers.photo[Self.newField], .string("new"))
    }

    func testNothingLeavesBeforeTheZoneWasReadAgain() throws {
        try start()
        try hers.launch(older: false)
        hers.edit("timeZoneIdentifier", .string("Etc/GMT-1"), at: 70)
        zone.isReachable = false
        hers.sync()
        zone.isReachable = true
        hers.coordinator.formats?.fetchCompleted()
        hers.driver.send(now: SyncFixtures.at(1_000))
        XCTAssertNil(onServer?["timeZoneIdentifier"], "an ordinary fetch is not enough")
        XCTAssertEqual(hers.coordinator.formats?.needsRefetch, true)

        try hers.launch(older: false)
        XCTAssertEqual(hers.coordinator.formats?.needsRefetch, true, "also after a restart")
        hers.sync()
        XCTAssertEqual(hers.coordinator.formats?.needsRefetch, false)
        XCTAssertEqual(onServer?["timeZoneIdentifier"], .string("Etc/GMT-1"))
        XCTAssertEqual(onServer?[Self.newField], .string("new"))
    }

    /// Edits from before the update still wait, others were made offline
    /// after it: all go out after the read, and none gives way to the older
    /// copy the read brings.
    func testEditsThatWaitedThroughTheUpdateAllGoOutAfterTheRead() throws {
        for space in [SyncSpace.shared, .own] {
            try start(in: space)
            let trip = SyncRecordKey(.trip, "t1")
            let words = SyncRecordKey(.memory, "w1")
            zone.isReachable = false
            hers.edit("timeZoneIdentifier", .string("Etc/GMT-1"), at: 70)
            hers.sync()
            try hers.launch(older: false)
            XCTAssertTrue(hers.coordinator.pending.hasPendingSave(Self.key), "\(space): still waits after the update")
            hers.edit("name", .string("Synthetic name"), at: 80, of: trip)
            hers.local.write(SyncFixtures.memory("w1", media: "m1", text: "offline", at: 90))
            hers.coordinator.localRecordChanged(words)
            hers.sync()
            XCTAssertNil(onServer?["timeZoneIdentifier"], "\(space)")

            zone.isReachable = true
            hers.sync()
            XCTAssertTrue(hers.coordinator.pending.isEmpty, "\(space)")
            his.sync()
            for device in [hers!, his!] {
                XCTAssertEqual(device.photo["timeZoneIdentifier"], .string("Etc/GMT-1"), "\(space)")
                XCTAssertEqual(device.photo[Self.newField], .string("new"), "\(space)")
                XCTAssertEqual(device.local.record(for: trip)?["name"], .string("Synthetic name"), "\(space)")
                XCTAssertEqual(device.local.record(for: words)?["text"], .string("offline"), "\(space)")
            }
        }
    }

    /// One record could not be read again: the others go on, and a save of it
    /// meets the server's copy instead of replacing it.
    func testARecordThatCouldNotBeReadAgainIsMergedWhenItIsSaved() throws {
        try start()
        try hers.launch(older: false, watched: false)
        hers.coordinator.forgetVersion(of: Self.key)
        hers.edit("timeZoneIdentifier", .string("Etc/GMT-1"), at: 70)
        hers.sync()
        for record in [hers.photo, try XCTUnwrap(onServer)] {
            XCTAssertEqual(record[Self.newField], .string("new"))
            XCTAssertEqual(record["timeZoneIdentifier"], .string("Etc/GMT-1"))
        }
    }

    /// The device has no version in common with the zone (it is damaged, or
    /// was forgotten by a restore): what it holds empty of a field added
    /// later may never have been read here.
    func testWithNoVersionInCommonAnUnreadFieldKeepsTheValueInTheZone() throws {
        let words = SyncRecordKey(.memory, "w1")
        let sealed = "sealedUntilBothWritten"
        for editedFirst in [true, false] {
            zone = InMemorySyncServer()
            his = try Device(isOwner: true, space: .own, server: zone, records: [
                SyncFixtures.trip("t1"), SyncFixtures.media("m1", trip: "t1"), SyncFixtures.memory("w1", media: "m1", text: "a")
            ], older: false)
            hers = try Device(isOwner: false, space: .own, server: zone, older: true)
            his.sync()
            hers.sync()
            his.edit(sealed, .bool(true), at: 60, of: words)
            his.sync()
            hers.sync()
            XCTAssertNil(hers.local.record(for: words)?[sealed])

            // Fetched with a queued edit, or met by the save.
            try hers.launch(older: false, watched: editedFirst)
            hers.coordinator.state.removeBase(words)
            hers.edit("text", .string("b"), at: 70, of: words)
            hers.sync()
            let held = zone.record(type: .memory, recordName: SyncRecordName.make(type: .memory, id: "w1"))
            for record in [held, hers.local.record(for: words)] {
                XCTAssertEqual(record?[sealed], .bool(true), "\(editedFirst)")
                XCTAssertEqual(record?["text"], .string("b"), "\(editedFirst)")
            }
        }
    }

    /// A field added to a released type needs `addedLater: true`. For a new
    /// type, raise the number by its fields.
    func testEveryFieldAddedToAReleasedTypeIsMarked() {
        let specs: [SyncFieldSpec] = SyncRecordType.allCases.flatMap { $0.spec.fields }
        XCTAssertEqual(specs.filter { !$0.isAddedLater }.count, 223)
    }

    // MARK: What is read again

    private func registry(_ understands: [String: String]?, in folder: URL) -> SyncDeviceRegistry {
        SyncDeviceRegistry(file: folder.appendingPathComponent("devices.json"), deviceID: "d", platform: "macOS", appVersion: "1", understands: understands)
    }

    func testOnlyTypesReadOtherwiseAreReadAgainAndAStoppedPassGoesOn() throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first: SyncDeviceRegistry = registry(Self.older, in: folder)
        XCTAssertTrue(first.mustReadAgain(.trip, recordName: "a"), "what an unwatched version knew is not certain")
        first.fetchFromStartCompleted()
        XCTAssertFalse(first.needsRefetch)
        try first.flush()

        let updated: SyncDeviceRegistry = registry(Self.newer, in: folder)
        XCTAssertTrue(updated.needsRefetch)
        XCTAssertFalse(updated.mustReadAgain(.trip, recordName: "a"))
        XCTAssertTrue(updated.mustReadAgain(.mediaItem, recordName: "a"))
        updated.didReadAgain(upTo: "b")
        try updated.flush()

        let goingOn: SyncDeviceRegistry = registry(Self.newer, in: folder)
        XCTAssertTrue(goingOn.needsRefetch)
        XCTAssertFalse(goingOn.mustReadAgain(.mediaItem, recordName: "b"))
        XCTAssertTrue(goingOn.mustReadAgain(.mediaItem, recordName: "c"))
        XCTAssertTrue(registry(["MediaItem": "later still"], in: folder).mustReadAgain(.mediaItem, recordName: "a"), "another update starts over")
        goingOn.fetchFromStartCompleted()
        try goingOn.flush()
        XCTAssertFalse(registry(Self.newer, in: folder).needsRefetch)
    }

    func testAFeatureSwitchedOnReadsTheZoneAgain() throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let off: [String: String] = SyncSchema.understanding(dailyCircles: true, coupleRituals: true, voiceMemories: false)
        XCTAssertNil(off["VoiceMemory"])
        XCTAssertNotNil(off["MediaItem"])
        let before: SyncDeviceRegistry = registry(off, in: folder)
        before.fetchFromStartCompleted()
        try before.flush()
        XCTAssertFalse(registry(off, in: folder).needsRefetch)
        let on: SyncDeviceRegistry = registry(SyncSchema.understanding(dailyCircles: true, coupleRituals: true, voiceMemories: true), in: folder)
        XCTAssertTrue(on.needsRefetch)
        XCTAssertFalse(on.mustReadAgain(.mediaItem, recordName: "a"))
        let noDaily: [String: String] = SyncSchema.understanding(dailyCircles: false, coupleRituals: true, voiceMemories: false)
        XCTAssertNotEqual(noDaily, off)
    }
}
