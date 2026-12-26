import Foundation
import XCTest
@testable import MomentsCore

/// What a person wrote on the other person's photo: when the photo leaves
/// their devices, the words stay in their library, unseen, and are on the
/// photo again when it comes back. The owner's side first, then the partner's.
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

    // MARK: The partner's side

    private static let onHisPhoto: [SyncRecord] = [
        F.memory("w", media: "m1", text: "her words"),
        F.comment("r", memory: "hism", text: "her reply"),
        R.photoNote("n", media: "m1"),
        R.revision("e", of: "w", by: SyncAccountMap.localAlias),
        R.chapterNote("about-t1", trip: "t1")
    ]

    private func hers(_ kind: ModelDevice.Kind, zone: InMemorySyncServer) throws -> ModelDevice {
        let device = try ModelDevice(kind: kind, isOwner: false, sharedZone: sharedZone, ownZone: zone, records: [])
        device.local.deletesAlongAsTheAppDoes = true
        device.local.keepsOwnMemoriesWithoutPhoto = true
        return device
    }

    private func expect(_ rows: [SyncRecord], on devices: [ModelDevice], _ present: Bool, _ message: String, line: UInt = #line) {
        for device in devices {
            for row in rows { XCTAssertEqual(device.has(row.type, row.id), present, "\(message): \(row.key) on \(device.kind)", line: line) }
        }
    }

    func testHerWordsOutliveAnUnshareOnAllHerDevices() throws {
        let zone = InMemorySyncServer()
        let mac = try device(.mac, isOwner: true, Self.library + [F.memory("hism", media: "m1", text: "his words")])
        let her: [ModelDevice] = [try hers(.mac, zone: zone), try hers(.mac, zone: zone), try hers(.phone, zone: zone)]
        func all(_ times: Int = 3) { for _ in 0..<times { sync(mac, times: 1); her.forEach { sync($0, times: 1) } } }
        all()
        for row in Self.onHisPhoto { her[0].macEdit(row) }
        all()
        expect(Self.onHisPhoto, on: her + [mac], true, "written")

        mac.sharedTrips = ["t2"]
        all()
        expect([F.media("m1", trip: "t1"), F.trip("t1")], on: her, false, "his photo and trip leave")
        expect(Self.onHisPhoto, on: her + [mac], true, "taken out of the share")
        for row in Self.onHisPhoto { XCTAssertTrue(inZone(row.type, row.id), "\(row.key)") }
        XCTAssertTrue(her.allSatisfy(\.nothingQueued))

        mac.sharedTrips = ["t1", "t2"]
        all()
        expect(Self.onHisPhoto + [F.media("m1", trip: "t1")], on: her + [mac], true, "shared again")
        for row in Self.onHisPhoto { her[1].local.applyDeletion(row.key) }
        all()
        expect(Self.onHisPhoto, on: her + [mac], false, "deleted by hand")
    }

    /// Shared again, what she deletes by hand goes from his devices too.
    func testDeletedByHandAfterSharingAgainGoesFromHisDevicesToo() throws {
        for kind in [ModelDevice.Kind.mac, .phone] {
            setUp()
            let zone = InMemorySyncServer()
            let mac = try device(.mac, isOwner: true, Self.library + [F.memory("hism", media: "m1", text: "his words")])
            let writer = try hers(.mac, zone: zone)
            sync(mac, writer)
            for row in Self.onHisPhoto { writer.macEdit(row) }
            sync(writer, mac)
            // From here on she uses one device only.
            let other = kind == .mac ? writer : try hers(.phone, zone: zone)
            sync(other, mac)
            mac.sharedTrips = ["t2"]
            sync(mac, other)
            expect(Self.onHisPhoto, on: [other, mac], true, "\(kind) unshared")
            mac.sharedTrips = ["t1", "t2"]
            sync(mac, other)
            let rows = Self.onHisPhoto.filter { kind == .mac || $0.type != .collectionMemory }
            for row in rows { if kind == .mac { other.local.applyDeletion(row.key) } else { other.phoneDelete(row.key) } }
            sync(other, mac)
            expect(rows, on: [other, mac], false, "\(kind) deleted by hand")
        }
    }

    /// The words are sent again also when her device was started afresh while
    /// the photo was away, and once more before its next pass.
    func testReturnedWordsAreSentAgainAfterARelaunch() throws {
        let folder = F.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = InMemorySyncLocalStore([])
        library.deletesAlongAsTheAppDoes = true
        library.keepsOwnMemoriesWithoutPhoto = true
        let hers = SyncAccountMap(currentAccountID: F.partnerAccount, partnerAccountID: F.ownerAccount)
        let his = SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount)
        func launch() throws -> SyncCoordinator {
            SyncCoordinator(accounts: hers, state: try SyncStateStore(folder: folder), database: .sharedDatabase, local: library)
        }
        func name(_ row: SyncRecord) -> String { SyncRecordName.make(type: row.type, id: hers.toWire(row).id) }
        let photos: [SyncRecord] = [F.trip("t1"), F.media("m1", trip: "t1"), F.memory("hism", media: "m1", text: "his words")]
        var device = try launch()
        for row in photos { device.fetched(his.toWire(row), recordName: SyncRecordName.make(type: row.type, id: row.id), systemFields: nil) }
        for row in Self.onHisPhoto { device.fetched(hers.toWire(row), recordName: name(row), systemFields: nil) }
        XCTAssertTrue(device.pending.isEmpty, "nothing had left")
        for row in photos.reversed() { device.fetchedDeletion(type: row.type, recordName: SyncRecordName.make(type: row.type, id: row.id)) }
        try device.flush(force: true)
        device = try launch()
        for row in photos { device.fetched(his.toWire(row), recordName: SyncRecordName.make(type: row.type, id: row.id), systemFields: nil) }
        try device.flush(force: true)
        device = try launch()
        for row in Self.onHisPhoto { XCTAssertTrue(device.pending.hasPendingSave(row.key), "\(row.key)") }
    }

    /// Photo ids come from the file: hers, deleted, may come back as his.
    func testAPhotoSheDeletedThatReturnsAsHis() throws {
        let zone = InMemorySyncServer()
        let mac = try device(.mac, isOwner: true, Self.library), first = try hers(.mac, zone: zone), second = try hers(.mac, zone: zone)
        sync(mac, first, second)
        first.macEdit(F.media("same", trip: "t1"))
        sync(first, mac, second)
        first.local.applyDeletion(SyncRecordKey(.mediaItem, "same"))
        sync(first, mac, second)
        mac.macEdit(F.media("same", trip: "t1"))
        sync(mac, first, second)
        let words = F.memory("w", media: "same", text: "her words")
        first.macEdit(words)
        sync(first, mac, second)
        mac.sharedTrips = ["t2"]
        sync(mac, first, second)
        XCTAssertFalse(first.has(.mediaItem, "same"))
        expect([words], on: [first, second, mac], true, "his photo left")
        XCTAssertTrue(inZone(.memory, "w"))
    }

    /// He deletes the photo for good: her words are still hers.
    func testHerWordsOutliveHisPhoto() throws {
        let zone = InMemorySyncServer()
        let mac = try device(.mac, isOwner: true, Self.library), her: [ModelDevice] = [try hers(.mac, zone: zone), try hers(.phone, zone: zone)]
        sync(mac, her[0], her[1])
        her[0].macEdit(Self.onHisPhoto[0])
        sync(her[0], mac, her[1])
        mac.local.applyDeletion(SyncRecordKey(.mediaItem, "m1"))
        sync(mac, her[0], her[1])
        expect([Self.onHisPhoto[0]], on: her, true, "his photo is gone")
        XCTAssertFalse(mac.has(.memory, "w"))
    }

    /// Deleted by hand on a device that had not heard of the unshare: gone on
    /// all her devices. His may keep it, as they can't tell this from a Mac
    /// up to 1.2.0 (``SyncCoordinator`` `wentWithWhatItIsAbout`).
    func testWhatSheDeletesMeanwhileStaysDeleted() throws {
        for (deviceIsPhone, unshareFirst) in [(false, false), (false, true), (true, false), (true, true)] {
            setUp()
            let zone = InMemorySyncServer()
            let mac = try device(.mac, isOwner: true, Self.library), first = try hers(.mac, zone: zone), other = try hers(deviceIsPhone ? .phone : .mac, zone: zone)
            sync(mac, first, other)
            first.macEdit(Self.onHisPhoto[0])
            sync(first, mac, other)
            mac.sharedTrips = ["t2"]
            if unshareFirst { sync(mac, first) }
            if deviceIsPhone { other.phoneDelete(SyncRecordKey(.memory, "w")) } else { other.local.applyDeletion(SyncRecordKey(.memory, "w")) }
            sync(other, mac, first)
            mac.sharedTrips = ["t1", "t2"]
            sync(mac, first, other, times: 4)
            expect([Self.onHisPhoto[0]], on: [first, other], false, "phone: \(deviceIsPhone), unshared first: \(unshareFirst)")
            XCTAssertFalse(inZone(.memory, "w"))
        }
    }

    /// Written offline on her own photo, or left over from a reply, after she
    /// deleted that photo or reply: it leaves the zone too.
    func testWhatHangsOffWhatSheDeletedLeavesTheZone() throws {
        let zone = InMemorySyncServer()
        let mac = try device(.mac, isOwner: true, Self.library + [F.memory("hism", media: "m1", text: "his words")])
        let first = try hers(.mac, zone: zone), second = try hers(.mac, zone: zone), phone = try hers(.phone, zone: zone)
        sync(mac, first, second, phone)
        let left: [SyncRecord] = [F.memory("late", media: "h", text: "written offline"), R.revision("e2", of: "r", by: SyncAccountMap.localAlias)]
        first.macEdit(F.media("h", trip: "t1"))
        first.macEdit(Self.onHisPhoto[1])
        first.macEdit(left[1])
        sync(first, mac, second, phone)
        XCTAssertTrue(inZone(.memoryRevision, "e2"))
        first.local.applyDeletion(SyncRecordKey(.mediaItem, "h"))
        first.local.remove(SyncRecordKey(.comment, "r"))
        sync(first, mac, second)
        // The phone sends before it fetches.
        phone.phoneWrite(left[0])
        for link in phone.links { link.driver.send() }
        XCTAssertTrue(inZone(.memory, "late"))
        sync(phone, first, second, mac)
        for row in left { XCTAssertFalse(inZone(row.type, row.id), "\(row.key)") }
    }

    /// Her own photo with her words on it: they go together, when she deletes
    /// it and when she takes it out of the share.
    func testHerWordsGoWithHerOwnPhoto() throws {
        for deletes in [true, false] {
            setUp()
            let zone = InMemorySyncServer()
            let mac = try device(.mac, isOwner: true, Self.library), first = try hers(.mac, zone: zone), second = try hers(.mac, zone: zone)
            sync(mac, first, second)
            let rows: [SyncRecord] = [F.memory("own", media: "h", text: "her words"), R.photoNote("own-note", media: "h")]
            first.macEdit(F.trip("home"))
            first.macEdit(F.media("h", trip: "t1"))
            for row in rows { first.macEdit(row) }
            sync(first, mac, second)
            expect(rows, on: [first, second, mac], true, "shared")
            if deletes {
                for row in rows { first.local.applyDeletion(row.key) }
                first.local.applyDeletion(SyncRecordKey(.mediaItem, "h"))
            } else {
                first.macEdit(F.media("h", trip: "home"))
            }
            sync(first, mac, second)
            expect(rows, on: [first, second], !deletes, "deletes: \(deletes)")
            for row in rows { XCTAssertFalse(inZone(row.type, row.id), "\(row.key), deletes: \(deletes)") }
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
