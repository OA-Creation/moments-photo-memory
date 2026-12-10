import Foundation
import XCTest
@testable import MomentsCore

/// Proves S3 part 2 closes all five known gaps pinned in
/// ``PhoneWriteRuleModelTests``, installs the coordinator's phone guard,
/// shares ``SyncRecord/anchorKeys(includingTrip:)``, and registers the phone
/// with format stamping via ``SyncDeviceRegistry``.
///
/// All records are synthetic.
final class PhoneWriteGuardTests: XCTestCase {
    private var zone: InMemorySyncServer!
    private var hisMac: StageOneDevice!
    private var hisPhone: StageOneDevice!
    private var herMac: StageOneDevice!
    private var herPhone: StageOneDevice!
    private var tempFolders: [URL] = []

    private static let hisLibrary: [SyncRecord] = [
        SyncFixtures.trip("t1", name: "Shared chapter"),
        SyncFixtures.trip("t2", name: "Second chapter"),
        SyncFixtures.place("p-city", name: "Synthetic City"),
        SyncFixtures.place("p-spot", name: "Synthetic Spot", parent: "p-city"),
        SyncFixtures.media("m1", trip: "t1", place: "p-spot", day: "2023-11-14"),
        SyncFixtures.media("m2", trip: "t2", day: "2023-12-01"),
        SyncFixtures.memory("mem1", media: "m1", text: "his words"),
        SyncFixtures.memory("mem2", media: "m2", text: "his second words"),
        PhoneRuleFixtures.revision("r1", of: "mem1", by: SyncAccountMap.localAlias),
        SyncFixtures.favorite(media: "m1", on: true)
    ]

    override func setUpWithError() throws {
        zone = InMemorySyncServer()
        hisMac = try StageOneDevice(kind: .mac, isOwner: true, zone: zone, records: Self.hisLibrary)
        herMac = try StageOneDevice(kind: .mac, isOwner: false, zone: zone)
        hisPhone = try StageOneDevice(kind: .phone, isOwner: true, zone: zone)
        herPhone = try StageOneDevice(kind: .phone, isOwner: false, zone: zone)
        hisMac.sharedTrips = ["t1"]
        settle()
    }

    override func tearDown() {
        for folder in tempFolders { try? FileManager.default.removeItem(at: folder) }
        tempFolders.removeAll()
    }

    private func settle(file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<4 {
            hisMac.macSync()
            herMac.macSync()
            hisPhone.phoneSync()
            herPhone.phoneSync()
        }
        for device in [hisMac!, herMac!, hisPhone!, herPhone!] {
            XCTAssertTrue(device.coordinator.pending.isEmpty, "every device has sent everything", file: file, line: line)
        }
    }

    private func inZone(_ type: SyncRecordType, _ id: String) -> Bool {
        zone.record(type: type, recordName: SyncRecordName.make(type: type, id: id)) != nil
    }

    // MARK: Phone guard (Goal 1)

    func testPhoneModeGuardRefusesReconcileAndUpdateSharedKeys() {
        XCTAssertTrue(hisPhone.coordinator.isPhoneMode)
        XCTAssertFalse(hisMac.coordinator.isPhoneMode)

        hisPhone.local.remove(SyncRecordKey(.trip, "t1"))
        hisPhone.local.remove(SyncRecordKey(.mediaItem, "m1"))
        hisPhone.local.remove(SyncRecordKey(.memory, "mem1"))

        hisPhone.coordinator.updateSharedKeys([])
        XCTAssertNil(hisPhone.coordinator.sharedKeys, "phone mode refuses updateSharedKeys")
        XCTAssertTrue(hisPhone.coordinator.pending.isEmpty)

        hisPhone.coordinator.reconcile(localRecords: Array(hisPhone.local.records.values))
        XCTAssertTrue(hisPhone.coordinator.pending.isEmpty, "phone mode refuses reconcile and queues no deletions")
    }

    // MARK: Gap 1 — hand deletion skips letGo when photo is missing on phone

    func testHandDeletionWhilePhotoIsMissingOnPhoneReachesZoneAndMac() {
        herPhone.phoneSave(writing: [SyncFixtures.memory("her-mem", media: "m1", text: "her words", at: 60)])
        settle()
        XCTAssertEqual(hisMac.text(of: "her-mem"), "her words")

        herPhone.local.remove(SyncRecordKey(.mediaItem, "m1"))
        herPhone.phoneSave(deleting: [SyncRecordKey(.memory, "her-mem")])
        settle()

        XCTAssertFalse(inZone(.memory, "her-mem"))
        XCTAssertNil(hisMac.text(of: "her-mem"))
        XCTAssertNil(herMac.text(of: "her-mem"))
        XCTAssertTrue(hisMac.has(.mediaItem, "m1"), "the photo itself stays")
    }

    // MARK: Gap 2 — deletion while first save is in flight leaves a tombstone

    func testHandDeletionWhileFirstSaveIsInFlightDeletesAfterSaveLands() {
        herPhone.phoneSave(writing: [SyncFixtures.comment("typo", memory: "mem1", text: "typo", at: 70)])
        let batch: [SyncOutgoing] = herPhone.coordinator.outgoingBatch()
        XCTAssertEqual(batch.count, 1)

        herPhone.phoneSave(deleting: [SyncRecordKey(.comment, "typo")])
        XCTAssertEqual(
            herPhone.coordinator.pending.pending(SyncRecordKey(.comment, "typo"))?.operation,
            .delete,
            "a hand deletion while the first save is in flight leaves a delete tombstone"
        )

        guard case .save(let record, let name, let fields, let change) = batch[0],
              case .saved(let stored, let systemFields)? = zone.save(record, recordName: name, systemFields: fields) else {
            return XCTFail("the comment was sent and saved")
        }
        herPhone.coordinator.didSave(change, serverRecord: stored, recordName: name, systemFields: systemFields)
        settle()

        XCTAssertFalse(herPhone.has(.comment, "typo"))
        XCTAssertFalse(inZone(.comment, "typo"))
        XCTAssertFalse(hisMac.has(.comment, "typo"))
    }

    func testCascadeDeletionWithPhotoWhileFirstSaveIsInFlightDoesNotDeleteFromZone() {
        hisPhone.phoneSave(writing: [SyncFixtures.memory("in-flight-mem", media: "m1", text: "written on phone", at: 75)])
        let batch: [SyncOutgoing] = hisPhone.coordinator.outgoingBatch()
        XCTAssertEqual(batch.count, 1)

        // Photo cleared locally together with its memory (not a hand deletion of the memory).
        hisPhone.phoneSave(deleting: [SyncRecordKey(.mediaItem, "m1"), SyncRecordKey(.memory, "in-flight-mem")])
        XCTAssertNil(
            hisPhone.coordinator.pending.pending(SyncRecordKey(.memory, "in-flight-mem")),
            "cascade deletion must not leave a delete tombstone"
        )

        guard case .save(let record, let name, let fields, let change) = batch[0],
              case .saved(let stored, let systemFields)? = zone.save(record, recordName: name, systemFields: fields) else {
            return XCTFail("the save landed")
        }
        hisPhone.coordinator.didSave(change, serverRecord: stored, recordName: name, systemFields: systemFields)
        settle()

        XCTAssertTrue(inZone(.memory, "in-flight-mem"))
        XCTAssertEqual(hisMac.text(of: "in-flight-mem"), "written on phone")
    }

    // MARK: Gap 3 — re-checking the write rule at outgoingBatch time

    func testWordsQueuedBeforeChapterLeavesShareAreHeldBackAtBatchTime() {
        hisMac.sharedTrips = ["t1", "t2"]
        settle()
        XCTAssertTrue(hisPhone.has(.mediaItem, "m2"))

        hisPhone.driver.server.isReachable = false
        hisPhone.phoneSave(writing: [
            SyncFixtures.memory("late", media: "m2", text: "written while t2 was shared", at: 90),
            SyncFixtures.comment("late-c", memory: "late", text: "reply on late", at: 91)
        ])
        hisPhone.driver.server.isReachable = true

        hisMac.sharedTrips = ["t1"]
        hisMac.macSync()
        XCTAssertFalse(inZone(.mediaItem, "m2"))

        settle()
        XCTAssertFalse(inZone(.memory, "late"))
        XCTAssertFalse(inZone(.comment, "late-c"))
        XCTAssertFalse(herMac.has(.memory, "late"))
        XCTAssertFalse(herMac.has(.comment, "late-c"))
        XCTAssertEqual(hisPhone.text(of: "late"), "written while t2 was shared", "words stay safely on his phone")
    }

    // MARK: Gap 4 — preserving queued words when fetch cascades deletion first

    func testWordsQueuedOnUnsharedPhotoSurviveCascadeDeletionWhenFetchComesFirst() {
        hisPhone.local.deletesAlongAsTheAppDoes = true
        hisMac.sharedTrips = ["t1", "t2"]
        settle()

        hisPhone.driver.server.isReachable = false
        hisPhone.phoneSave(writing: [
            SyncFixtures.memory("late", media: "m2", text: "written while t2 was shared", at: 90),
            PhoneRuleFixtures.revision("late-rev", of: "late", by: SyncAccountMap.localAlias)
        ])
        hisPhone.driver.server.isReachable = true

        hisMac.sharedTrips = ["t1"]
        hisMac.macSync()
        hisPhone.driver.fetch()

        XCTAssertFalse(hisPhone.has(.mediaItem, "m2"), "the unshared photo left the phone")
        XCTAssertEqual(hisPhone.text(of: "late"), "written while t2 was shared", "queued words survive SwiftData cascade")
        XCTAssertTrue(hisPhone.has(.memoryRevision, "late-rev"), "its earlier version survives too")

        settle()
        XCTAssertEqual(hisPhone.text(of: "late"), "written while t2 was shared")
        XCTAssertFalse(inZone(.memory, "late"), "not sent while t2 is unshared")
        XCTAssertFalse(herMac.has(.memory, "late"))

        // When his Mac shares t2 again, catchUp sends the preserved words up.
        hisMac.sharedTrips = ["t1", "t2"]
        settle()
        XCTAssertTrue(inZone(.memory, "late"))
        XCTAssertEqual(hisMac.text(of: "late"), "written while t2 was shared")
        XCTAssertEqual(herMac.text(of: "late"), "written while t2 was shared")
    }

    // MARK: Gap 5 — slow clock edit resolved as conflict during catchUp

    func testSlowClockEditOnPhoneResolvesAsConflictWithZoneWinningAndRevisionKept() {
        var newer: SyncRecord = hisMac.record(.memory, "mem1")!
        newer["text"] = .string("mac words")
        newer["updatedAt"] = .date(SyncFixtures.at(300))
        hisMac.macEdit(newer)
        settle()

        var onPhone: SyncRecord = newer
        onPhone["text"] = .string("phone words, written later")
        onPhone["updatedAt"] = .date(SyncFixtures.at(290))
        hisPhone.local.write(onPhone)

        settle()
        for device in [hisMac!, herMac!, hisPhone!, herPhone!] {
            XCTAssertEqual(device.text(of: "mem1"), "mac words", "the zone's copy wins everywhere")
            let conflictRevisions: [SyncRecord] = device.local.records.values.filter {
                $0.type == .memoryRevision && $0.id != "r1" && $0["reason"] == .string(SyncMerger.conflictReason)
            }
            XCTAssertEqual(
                conflictRevisions.map { $0["text"] },
                [.string("phone words, written later")],
                "the phone's words are preserved as an earlier version everywhere"
            )
        }
    }

    // MARK: Shared anchorKeys (Goal 4a)

    func testSharedAnchorKeysDifferOnlyOnMediaItemTrip() {
        let photo: SyncRecord = SyncFixtures.media("m1", trip: "t1")
        XCTAssertEqual(photo.anchorKeys(includingTrip: true), [SyncRecordKey(.trip, "t1")])
        XCTAssertEqual(photo.anchorKeys(includingTrip: false), [])

        let memory: SyncRecord = SyncFixtures.memory("mem1", media: "m1", text: "words")
        XCTAssertEqual(memory.anchorKeys(includingTrip: true), [SyncRecordKey(.mediaItem, "m1")])
        XCTAssertEqual(memory.anchorKeys(includingTrip: false), [SyncRecordKey(.mediaItem, "m1")])

        let rule = PhoneWriteRule(accounts: hisPhone.coordinator.accounts, zone: .shared)
        for record in PhoneRuleFixtures.library {
            XCTAssertEqual(rule.restsOn(record), record.anchorKeys(includingTrip: false), "\(record.key)")
        }
    }

    // MARK: Phone device registration and fmt stamping (Goal 5 / S1)

    func testPhoneRegistersDeviceInZoneAndStampsFormatOnSavedRecords() throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        tempFolders.append(folder)
        let now = SyncFixtures.at(500)
        let registry = SyncDeviceRegistry(
            file: folder.appendingPathComponent("devices.json"),
            deviceID: "phone-device-1",
            platform: "iOS",
            appVersion: "0.11.0 (1)"
        )
        hisPhone.coordinator.formats = registry
        let freshDriver = InMemorySyncDriver(coordinator: hisPhone.coordinator, server: zone)
        freshDriver.fetch()
        hisPhone.phoneSave(writing: [SyncFixtures.memory("fmt-mem", media: "m1", text: "stamped on phone", at: 501)])
        freshDriver.send(now: now)

        XCTAssertTrue(zone.deviceRecordNames.contains("device-phone-device-1"), "the phone registered itself in the zone")
        let saved: SyncRecord = try XCTUnwrap(
            zone.record(type: .memory, recordName: SyncRecordName.make(type: .memory, id: "fmt-mem"))
        )
        XCTAssertEqual(SyncFormat.format(of: saved), registry.writeFormat(now: now), "every record the phone sends carries fmt")
    }
}
