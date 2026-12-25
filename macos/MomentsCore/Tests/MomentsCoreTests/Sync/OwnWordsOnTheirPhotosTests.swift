import Foundation
import XCTest
@testable import MomentsCore

/// What the owner wrote on the partner's photo: when the photo leaves the
/// owner's devices, the words stay in the owner's library, unseen, and are
/// on the photo again when it comes back.
final class OwnWordsOnTheirPhotosTests: XCTestCase {
    private typealias F = SyncFixtures
    private typealias R = PhoneRuleFixtures

    private static let words: [SyncRecord] = [
        F.memory("mine", media: "theirs", text: "own words"),
        F.comment("reply", memory: "hermem", text: "own reply"),
        R.photoNote("note", media: "theirs"),
        R.revision("earlier", of: "mine", by: SyncAccountMap.localAlias)
    ]

    private var sharedZone: InMemorySyncServer!
    private var hisZone: InMemorySyncServer!

    override func setUp() {
        sharedZone = InMemorySyncServer()
        hisZone = InMemorySyncServer()
    }

    private func device(_ kind: ModelDevice.Kind, isOwner: Bool, _ records: [SyncRecord] = []) throws -> ModelDevice {
        let device = try ModelDevice(kind: kind, isOwner: isOwner, sharedZone: sharedZone, ownZone: isOwner ? hisZone : InMemorySyncServer(), records: records)
        if isOwner { device.sharedTrips = ["t1", "t2"] }
        device.local.deletesAlongAsTheAppDoes = true
        device.local.keepsOwnMemoriesWithoutPhoto = isOwner
        return device
    }

    private func sync(_ devices: ModelDevice..., times: Int = 3) {
        for _ in 0..<times {
            for device in devices {
                device.kind == .mac ? device.macSync() : device.phoneSync()
                device.shared.coordinator.settleDroppedAfterFetch { _ in false }
            }
        }
    }

    /// A note's id carries its writer's account, on his devices the alias.
    private func missing(on device: ModelDevice) -> [String] {
        Self.words.filter { device.local.record(for: $0.key) == nil }.map { "\($0.type) \($0.id)" }
    }

    private func inZone(_ type: SyncRecordType, _ id: String) -> Bool {
        sharedZone.record(type: type, recordName: SyncRecordName.make(type: type, id: id)) != nil
    }

    /// Her photo with her memory in his trip t1, and his words on both.
    private func written(his: [ModelDevice], herMac: ModelDevice, on writer: ModelDevice) {
        for _ in 0..<3 { his.forEach { sync($0, times: 1) }; sync(herMac, times: 1) }
        herMac.macEdit(F.media("theirs", trip: "t1"))
        herMac.macEdit(F.memory("hermem", media: "theirs", text: "her words"))
        for _ in 0..<3 { sync(herMac, times: 1); his.forEach { sync($0, times: 1) } }
        for row in Self.words { writer.macEdit(row) }
        for _ in 0..<4 { his.forEach { sync($0, times: 1) }; sync(herMac, times: 1) }
        for device in his { XCTAssertEqual(missing(on: device), [], "written") }
    }

    private static let library: [SyncRecord] = [F.trip("t1"), F.trip("t2"), F.media("m1", trip: "t1"), F.media("m2", trip: "t2")]

    func testOwnWordsOutliveAnUnshareAndComeBackWithThePhoto() throws {
        for herMacSyncs in [false, true] {
            setUp()
            let mac = try device(.mac, isOwner: true, Self.library), second = try device(.mac, isOwner: true)
            let phone = try device(.phone, isOwner: true), herMac = try device(.mac, isOwner: false)
            written(his: [mac, second, phone], herMac: herMac, on: mac)
            for each in [mac, second] { each.sharedTrips = ["t2"] }
            sync(mac, times: 1)
            if herMacSyncs { sync(herMac, mac, second, phone) }
            XCTAssertFalse(mac.has(.mediaItem, "theirs"), "her photo leaves, as before")
            for each in [mac, second, phone] {
                XCTAssertEqual(missing(on: each), [], "\(each.kind), her Mac synced: \(herMacSyncs)")
                XCTAssertFalse(each.has(.mediaItem, "theirs") && herMacSyncs)
            }
            for each in [mac, second] { each.sharedTrips = ["t1", "t2"] }
            sync(mac, herMac, second, phone, times: 5)
            for each in [mac, second, phone, herMac] {
                XCTAssertTrue(each.has(.mediaItem, "theirs"))
                XCTAssertEqual(each.local.record(for: SyncRecordKey(.memory, "mine"))?.string("text"), "own words")
                XCTAssertTrue(each.has(.comment, "reply"))
            }
            XCTAssertTrue(inZone(.memory, "mine"))
            XCTAssertTrue(mac.nothingQueued)
            // Back to normal: what he changes and deletes goes out.
            mac.macEdit(F.memory("mine", media: "theirs", text: "changed later", at: 500))
            mac.local.remove(SyncRecordKey(.comment, "reply"))
            sync(mac, herMac, second, phone)
            for each in [mac, second, phone, herMac] {
                XCTAssertEqual(each.local.record(for: SyncRecordKey(.memory, "mine"))?.string("text"), "changed later")
                XCTAssertFalse(each.has(.comment, "reply"))
            }
        }
    }

    /// Changed or deleted on his other Mac, which had not heard of it, while
    /// this one had taken the trip out: the later choice wins.
    func testAChangeOnAnotherDeviceMeanwhileWins() throws {
        for (deletes, herMacSyncs) in [(false, false), (false, true), (true, false), (true, true)] {
            setUp()
            let mac = try device(.mac, isOwner: true, Self.library), second = try device(.mac, isOwner: true), herMac = try device(.mac, isOwner: false)
            written(his: [mac, second], herMac: herMac, on: mac)
            mac.sharedTrips = ["t2"]
            sync(mac, times: 1)
            if herMacSyncs { sync(herMac, mac) }
            if deletes { second.local.applyDeletion(SyncRecordKey(.memory, "mine")) } else {
                second.macEdit(F.memory("mine", media: "theirs", text: "newer words", at: 400))
            }
            second.syncSharedZone()
            for each in [mac, second] { each.sharedTrips = ["t2"] }
            sync(mac, second)
            for each in [mac, second] { each.sharedTrips = ["t1", "t2"] }
            sync(mac, herMac, second, times: 5)
            for each in [mac, second, herMac] {
                XCTAssertTrue(each.has(.mediaItem, "theirs"))
                XCTAssertEqual(each.local.record(for: SyncRecordKey(.memory, "mine"))?.string("text"), deletes ? nil : "newer words",
                               "deletes: \(deletes), her Mac synced: \(herMacSyncs)")
            }
        }
    }

    /// Her own zone, on her own photo: a note another Mac of hers wrote goes
    /// with the photo she deletes, as before.
    func testANoteOnAPhotoDeletedForGoodStillGoes() throws {
        let herZone = InMemorySyncServer()
        func hers(_ records: [SyncRecord]) throws -> ModelDevice {
            let device = try ModelDevice(kind: .mac, isOwner: false, sharedZone: sharedZone, ownZone: herZone, records: records)
            device.local.deletesAlongAsTheAppDoes = true
            return device
        }
        let first = try hers([F.trip("home"), F.media("p", trip: "home")]), second = try hers([])
        sync(first, second)
        second.macEdit(R.photoNote("n", media: "p"))
        sync(second, times: 1)
        first.local.applyDeletion(SyncRecordKey(.mediaItem, "p"))
        first.syncOwnZone()
        sync(second)
        XCTAssertFalse(second.has(.mediaItem, "p"))
        XCTAssertFalse(second.has(.photoNote, "n"))
    }

    /// She takes the photo out herself.
    func testOwnWordsStayWhenSheTakesHerPhotoOut() throws {
        let mac = try device(.mac, isOwner: true, Self.library), phone = try device(.phone, isOwner: true), herMac = try device(.mac, isOwner: false)
        written(his: [mac, phone], herMac: herMac, on: mac)
        herMac.macEdit(F.trip("home"))
        herMac.macEdit(F.media("theirs", trip: "home"))
        sync(herMac, mac, phone, times: 4)
        for each in [mac, phone] {
            XCTAssertFalse(each.has(.mediaItem, "theirs"))
            XCTAssertFalse(each.has(.memory, "hermem"), "her words go with her photo")
            XCTAssertEqual(missing(on: each), [], "\(each.kind)")
        }
    }

    /// Words deleted by hand stay deleted, on every device.
    func testWhatIsDeletedByHandStaysDeleted() throws {
        let mac = try device(.mac, isOwner: true, Self.library), second = try device(.mac, isOwner: true)
        let phone = try device(.phone, isOwner: true), herMac = try device(.mac, isOwner: false)
        written(his: [mac, second, phone], herMac: herMac, on: mac)
        mac.local.applyDeletion(SyncRecordKey(.memory, "mine"))
        sync(mac, herMac, second, phone, times: 3)
        for each in [mac, second] { each.sharedTrips = ["t2"] }
        sync(mac, herMac, second, phone, times: 3)
        for each in [mac, second] { each.sharedTrips = ["t1", "t2"] }
        sync(mac, herMac, second, phone, times: 4)
        for each in [mac, second, phone, herMac] { XCTAssertFalse(each.has(.memory, "mine"), "\(each.kind)") }
    }
}
