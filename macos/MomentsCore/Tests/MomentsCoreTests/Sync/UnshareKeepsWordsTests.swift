import Foundation
import XCTest
@testable import MomentsCore

/// The owner takes a trip out of the share: what the partner wrote on the
/// owner's photos stays with the owner, as the app says. The partner's Mac
/// (up to 1.2.0) takes those words out of the zone after the photos.
final class UnshareKeepsWordsTests: XCTestCase {
    private typealias F = SyncFixtures
    private typealias R = PhoneRuleFixtures
    private static let hers = F.partnerAccount

    /// What she writes on his photo m1, in trip t1, in every form there is.
    /// Her ids, as his devices spell them.
    private static let herWords: [SyncRecord] = [
        F.memory("w", media: "m1", text: "her words"),
        F.comment("reply", memory: "own", text: "her reply"),
        F.comment("thread", memory: "own", parent: "reply", text: "her second reply"),
        F.favorite(media: "m1", on: true),
        R.photoNote("pn", media: "m1"),
        R.placeName(media: "m1", place: "spot"),
        R.revision("kept", of: "w", by: SyncAccountMap.localAlias),
        R.chapterNote("trip-note", trip: "t1")
    ]
    private static let onHisSide: [SyncRecordKey] = herWords.map { row in
        row.type.spec.ownership.isPerAccount ? SyncRecordKey(row.type, row.id.replacingOccurrences(of: SyncAccountMap.localAlias, with: hers)) : row.key
    }

    private var sharedZone: InMemorySyncServer!
    private var hisZone: InMemorySyncServer!

    override func setUp() {
        herMacIsOld = true
        sharedZone = InMemorySyncServer()
        hisZone = InMemorySyncServer()
    }

    private static let hisLibrary: [SyncRecord] = [
        F.trip("t1"), F.trip("t2"), F.place("spot", name: "Synthetic Spot"),
        F.media("m1", trip: "t1", place: "spot"), F.media("m2", trip: "t2", day: "2023-12-01"),
        F.memory("own", media: "m1", text: "his words"), F.tag("tag", name: "Synthetic"), F.mediaTag(media: "m1", tag: "tag")
    ]

    private func his(_ kind: ModelDevice.Kind, _ records: [SyncRecord] = []) throws -> ModelDevice {
        let device = try ModelDevice(kind: kind, isOwner: true, sharedZone: sharedZone, ownZone: hisZone, records: records)
        device.sharedTrips = ["t1", "t2"]
        device.local.deletesAlongAsTheAppDoes = true
        return device
    }

    private func her(_ kind: ModelDevice.Kind) throws -> ModelDevice {
        let device = try ModelDevice(kind: kind, isOwner: false, sharedZone: sharedZone, ownZone: InMemorySyncServer())
        device.local.deletesAlongAsTheAppDoes = true
        return device
    }

    private func sync(_ devices: ModelDevice..., times: Int = 3) {
        for _ in 0..<times {
            for device in devices {
                device.kind == .mac ? device.macSync() : device.phoneSync()
                // As the app does after each fetch.
                device.shared.coordinator.settleDroppedAfterFetch { _ in false }
                if !device.isOwner, herMacIsOld { takeOutAsUpTo120() }
            }
        }
    }

    private var herMacIsOld = true
    /// Up to 1.2.0 the partner's Mac took the partner's text out of the zone
    /// after the photo or trip it is about. Such a Mac may still be in use.
    private func takeOutAsUpTo120() {
        for key in Self.onHisSide where key.type.spec.fields.contains(where: \.isAuthoredText) || key.type == .memoryRevision {
            let about: SyncRecordKey = key.type == .collectionMemory ? SyncRecordKey(.trip, "t1") : SyncRecordKey(.mediaItem, "m1")
            if !inZone(about), inZone(key) { sharedZone.delete(key.type, recordName: SyncRecordName.make(type: key.type, id: key.id)) }
        }
    }

    private func missing(on device: ModelDevice) -> [String] {
        Self.onHisSide.filter { device.local.record(for: $0) == nil }.map { "\($0.type) \($0.id)" }
    }

    private func inZone(_ key: SyncRecordKey) -> Bool {
        sharedZone.record(type: key.type, recordName: SyncRecordName.make(type: key.type, id: key.id)) != nil
    }

    /// Shared, and everything she wrote is on his devices.
    private func sharedWithHerWords(_ hers: ModelDevice, _ his: ModelDevice...) {
        for _ in 0..<3 { his.forEach { sync($0, times: 1) }; sync(hers, times: 1) }
        for row in Self.herWords { hers.macEdit(row) }
        for _ in 0..<3 { sync(hers, times: 1); his.forEach { sync($0, times: 1) } }
        for device in his { XCTAssertEqual(missing(on: device), [], "all of it arrived") }
    }

    // MARK: Taking a trip out of the share

    func testHerWordsStayOnHisMac() throws {
        let hisMac = try his(.mac, Self.hisLibrary), herMac = try her(.mac)
        sharedWithHerWords(herMac, hisMac)
        hisMac.sharedTrips = ["t2"]
        sync(hisMac, times: 1)
        sync(herMac, hisMac)
        XCTAssertFalse(inZone(SyncRecordKey(.memory, "w")), "her Mac took them out of the zone")
        XCTAssertFalse(inZone(SyncRecordKey(.mediaItem, "m1")))
        XCTAssertFalse(herMac.has(.mediaItem, "m1"), "she no longer sees the trip")
        XCTAssertEqual(missing(on: hisMac), [])
        XCTAssertTrue(hisMac.has(.mediaTag, "m1:tag"))
        XCTAssertTrue(hisMac.nothingQueued)
    }

    /// The other Mac and the iPhone learn of it from the zones alone.
    func testHerWordsStayOnHisOtherDevices() throws {
        let hisMac = try his(.mac, Self.hisLibrary), second = try his(.mac), phone = try his(.phone), herMac = try her(.mac)
        sharedWithHerWords(herMac, hisMac, second, phone)
        hisMac.sharedTrips = ["t2"]
        sync(hisMac, times: 1)
        // Both were off until her Mac had cleaned up. The second Mac still
        // believes the trip is shared when the deletions arrive.
        sync(herMac, hisMac)
        second.fetch(second.shared)
        XCTAssertEqual(missing(on: second), [])
        second.sharedTrips = ["t2"]
        sync(second, phone, hisMac, herMac)
        for device in [hisMac, second, phone] { XCTAssertEqual(missing(on: device), []) }
        XCTAssertFalse(inZone(SyncRecordKey(.mediaItem, "m1")))
    }

    /// Told of the choice first, a second Mac takes the photo out as well:
    /// its own removal is then what the words' deletion follows.
    func testHerWordsStayOnAMacThatAlreadyKnewOfIt() throws {
        let hisMac = try his(.mac, Self.hisLibrary), second = try his(.mac), herMac = try her(.mac)
        sharedWithHerWords(herMac, hisMac, second)
        for device in [hisMac, second] { device.sharedTrips = ["t2"] }
        second.syncSharedZone(sending: false)
        sync(hisMac, times: 1)
        sync(herMac, times: 2)
        sync(second, hisMac, herMac)
        for device in [hisMac, second] { XCTAssertEqual(missing(on: device), []) }
    }

    /// His iPhone takes the trip out; there is no Mac on his side.
    func testHerWordsStayWhenHisPhoneTakesTheTripOut() throws {
        for scale in [false, true] {
            let zone = InMemorySyncServer()
            var remaining: Set<String> = ["t1", "t2"]
            let state = try SyncStateStore(folder: F.temporaryFolder())
            let local = InMemorySyncLocalStore(Self.hisLibrary)
            local.deletesAlongAsTheAppDoes = true
            let accounts = SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: Self.hers)
            let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, local: local, scaleEnabled: scale)
            // The own zone has his library.
            coordinator.otherZonesHold = { key in Self.hisLibrary.contains { $0.key == key } }
            let writer = PhoneSyncWriter(coordinator: coordinator, zone: .shared, libraryWritePolicy: .stage3(isOwner: { true }, ownerSharedTripIDs: { remaining }))
            let driver = InMemorySyncDriver(coordinator: coordinator, server: zone)
            func phoneSync() {
                driver.fetch()
                coordinator.settleDroppedAfterFetch { _ in false }
                writer.catchUp(localRecords: Array(local.records.values))
                driver.send()
            }
            let herMac = try ModelDevice(kind: .mac, isOwner: false, sharedZone: zone, ownZone: InMemorySyncServer())
            herMac.local.deletesAlongAsTheAppDoes = true
            writer.shareTrips(["t1", "t2"], localRecords: Self.hisLibrary)
            for _ in 0..<3 { phoneSync(); herMac.macSync() }
            for row in Self.herWords { herMac.macEdit(row) }
            for _ in 0..<3 { herMac.macSync(); phoneSync() }
            XCTAssertEqual(Self.onHisSide.filter { local.record(for: $0) == nil }, [])
            remaining = ["t2"]
            writer.unshareTrips(["t1"], remainingSharedTripIDs: remaining)
            for _ in 0..<3 { phoneSync(); herMac.macSync() }
            XCTAssertNil(zone.record(type: .memory, recordName: SyncRecordName.make(type: .memory, id: "w")))
            XCTAssertEqual(Self.onHisSide.filter { local.record(for: $0) == nil }, [])
        }
    }

    // MARK: The order things arrive in

    /// Takes his photo m1, and her words after it, out of the zone, and hands
    /// another Mac of his the deletions as `batches`.
    private func deliver(_ batches: [[SyncRecordKey]]) throws -> ModelDevice {
        setUp()
        let hisMac = try his(.mac, Self.hisLibrary), second = try his(.mac), herMac = try her(.mac)
        sharedWithHerWords(herMac, hisMac, second)
        for batch in batches {
            for key in SyncCoordinator.photosFirst(batch, type: { $0.type }) {
                let name = SyncRecordName.make(type: key.type, id: key.id)
                second.shared.coordinator.fetchedDeletion(type: key.type, recordName: name)
            }
        }
        return second
    }

    func testInOneFetchTheOrderDoesNotMatter() throws {
        let gone = [SyncRecordKey(.mediaItem, "m1"), SyncRecordKey(.trip, "t1"), SyncRecordKey(.memory, "own")]
        let words = Self.onHisSide.filter { $0.type != .favorite && $0.type != .placeOverride }
        for order in [gone + words, words + gone, Array((gone + words).reversed())] {
            XCTAssertEqual(missing(on: try deliver([order])), [])
        }
    }

    /// A long removal goes out in parts: his memory may leave the zone, and
    /// her Mac its replies, before the photo does.
    func testAReplyStaysWhenOnlyHisMemoryHasLeftYet() throws {
        let second = try deliver([[SyncRecordKey(.memory, "own")], [SyncRecordKey(.comment, "reply")], [SyncRecordKey(.mediaItem, "m1")]])
        XCTAssertTrue(second.has(.comment, "reply"))
    }

    /// So may the trip, with its photos still there.
    func testANoteAboutTheTripStaysWhenOnlyTheTripHasLeftYet() throws {
        let second = try deliver([[SyncRecordKey(.trip, "t1")], [SyncRecordKey(.collectionMemory, "trip-note")]])
        XCTAssertTrue(second.has(.collectionMemory, "trip-note"))
    }

    /// Fetched before the photo left, the deletion was made by hand. Listed
    /// with it, nobody can tell: a deleted text too many is better kept than
    /// a kept one lost.
    func testDeletedByHandJustBeforeThePhotoLeaves() throws {
        let photo = SyncRecordKey(.mediaItem, "m1"), words = SyncRecordKey(.memory, "w")
        XCTAssertFalse(try deliver([[words], [photo]]).has(.memory, "w"))
        XCTAssertTrue(try deliver([[words, photo]]).has(.memory, "w"))
    }

    // MARK: Deleted on purpose

    func testWhatSheDeletesWhileItIsSharedGoesFromHisDevices() throws {
        let hisMac = try his(.mac, Self.hisLibrary), phone = try his(.phone), herMac = try her(.mac)
        sharedWithHerWords(herMac, hisMac, phone)
        for row in Self.herWords { herMac.local.remove(row.key) }
        sync(herMac, hisMac, phone)
        XCTAssertEqual(missing(on: hisMac).count, Self.herWords.count, "\(missing(on: hisMac))")
        XCTAssertEqual(missing(on: phone).count, Self.herWords.count, "\(missing(on: phone))")
        XCTAssertEqual(hisMac.text(of: "own"), "his words")
    }

    /// He deletes his own photo: her memory on it goes with it. Her replies and
    /// notes stay unseen until her Mac's deletion, which a newer one never sends.
    func testDeletingThePhotoTakesHerWordsAlong() throws {
        let hisMac = try his(.mac, Self.hisLibrary), phone = try his(.phone), herMac = try her(.mac)
        sharedWithHerWords(herMac, hisMac, phone)
        hisMac.local.applyDeletion(SyncRecordKey(.mediaItem, "m1"))
        sync(hisMac, herMac, phone, times: 4)
        for device in [hisMac, phone] {
            XCTAssertFalse(device.has(.mediaItem, "m1"))
            XCTAssertFalse(device.has(.memory, "w"))
        }
    }

    /// She takes her own photo out, and he has the same file: her words leave
    /// with her photo.
    func testWordsOnHerOwnPhotoLeaveWithIt() throws {
        let hisMac = try his(.mac, Self.hisLibrary), herMac = try her(.mac)
        sync(hisMac, herMac)
        herMac.macEdit(F.trip("home"))
        herMac.macEdit(F.media("both", trip: "t1"))
        herMac.macEdit(F.memory("on-hers", media: "both", text: "her words"))
        sync(herMac, hisMac)
        XCTAssertTrue(hisMac.has(.memory, "on-hers"))
        hisMac.local.ownImports = ["both"]
        herMac.macEdit(F.media("both", trip: "home"))
        sync(herMac, hisMac)
        XCTAssertTrue(hisMac.has(.mediaItem, "both"))
        XCTAssertFalse(hisMac.has(.memory, "on-hers"))
    }

    /// The same file is his too, in a trip he does not share: the zone's photo
    /// is hers, and her words on it go when she deletes them or takes it out.
    func testOnHerPhotoWhoseFileHeKeepsPrivateSheDecides() throws {
        for takesPhotoOut in [false, true] {
            setUp()
            let hisMac = try his(.mac, Self.hisLibrary + [F.trip("private"), F.media("both", trip: "private")]), herMac = try her(.mac)
            sync(hisMac, herMac)
            herMac.macEdit(F.trip("home"))
            herMac.macEdit(F.media("both", trip: "t1"))
            herMac.macEdit(F.memory("on-hers", media: "both", text: "her words"))
            sync(herMac, hisMac)
            XCTAssertTrue(hisMac.has(.memory, "on-hers"))
            if takesPhotoOut { herMac.macEdit(F.media("both", trip: "home")) } else { herMac.local.remove(SyncRecordKey(.memory, "on-hers")) }
            sync(herMac, hisMac)
            XCTAssertFalse(hisMac.has(.memory, "on-hers"))
            XCTAssertEqual(hisMac.local.record(for: SyncRecordKey(.mediaItem, "both"))?.string("tripID"), "private")
        }
    }

    /// The app is started again between the photo's deletion and the words'.
    func testWhosePhotoItWasOutlivesARelaunch() throws {
        for hersInZone in [false, true] {
            let folder = F.temporaryFolder()
            let library = InMemorySyncLocalStore(hersInZone ? [] : [F.media("p", trip: "t1")])
            func launch() throws -> SyncCoordinator {
                SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: Self.hers),
                                state: try SyncStateStore(folder: folder), database: .privateDatabase, local: library)
            }
            let from = SyncAccountMap(currentAccountID: hersInZone ? Self.hers : F.ownerAccount, partnerAccountID: nil)
            let herMap = SyncAccountMap(currentAccountID: Self.hers, partnerAccountID: F.ownerAccount)
            let photo = SyncRecordName.make(type: .mediaItem, id: "p"), words = SyncRecordName.make(type: .memory, id: "w")
            var mac = try launch()
            mac.fetched(from.toWire(F.media("p", trip: "t1")), recordName: photo, systemFields: nil)
            mac.fetched(herMap.toWire(F.memory("w", media: "p", text: "her words")), recordName: words, systemFields: nil)
            XCTAssertNotNil(library.record(for: SyncRecordKey(.memory, "w")))
            // He has the same file.
            library.ownImports = hersInZone ? ["p"] : []
            if hersInZone {
                mac.fetchedDeletion(type: .mediaItem, recordName: photo)
            } else {
                mac.otherZonesHold = { $0 == SyncRecordKey(.mediaItem, "p") }
                mac.fetchedDeletion(type: .mediaItem, recordName: photo)
                mac.settleDroppedAfterFetch { _ in false }
            }
            try mac.flush(force: true)
            mac = try launch()
            mac.fetchedDeletion(type: .memory, recordName: words)
            XCTAssertNotNil(library.record(for: SyncRecordKey(.mediaItem, "p")))
            XCTAssertEqual(library.record(for: SyncRecordKey(.memory, "w")) == nil, hersInZone)
        }
    }

    // MARK: Shared again

    /// What her Mac still has is there again as it is there, once.
    func testSharedAgainNothingIsDoubledOrOlder() throws {
        // An old Mac deletes in the zone what it keeps itself; taken out by
        // the test, the deletion would reach it as one from another device.
        herMacIsOld = false
        let hisMac = try his(.mac, Self.hisLibrary), herMac = try her(.mac)
        sharedWithHerWords(herMac, hisMac)
        hisMac.sharedTrips = ["t2"]
        sync(hisMac, times: 1)
        sync(herMac, hisMac)
        // Her reply is still on her Mac, and she writes on.
        XCTAssertTrue(herMac.has(.comment, "reply"))
        herMac.macEdit(F.comment("reply", memory: "own", text: "her later reply", at: 90))
        hisMac.sharedTrips = ["t1", "t2"]
        sync(hisMac, herMac, times: 4)
        XCTAssertEqual(missing(on: hisMac), [])
        XCTAssertEqual(hisMac.local.record(for: SyncRecordKey(.comment, "reply"))?.string("text"), "her later reply")
        XCTAssertEqual(hisMac.local.records.keys.filter { $0.type == .comment }.count, 2)
        XCTAssertEqual(hisMac.text(of: "w"), "her words")
        XCTAssertTrue(hisMac.nothingQueued)
        // From here on a deletion by hand counts again.
        herMac.local.remove(SyncRecordKey(.comment, "reply"))
        sync(herMac, hisMac)
        XCTAssertFalse(hisMac.has(.comment, "reply"))
    }

    /// He shares it again at once: her Mac had seen the trip leave, and its
    /// deletions go out only after the photo is back in the zone.
    func testSharedAgainBeforeHerMacSentItsDeletions() throws {
        let hisMac = try his(.mac, Self.hisLibrary), herMac = try her(.mac)
        sharedWithHerWords(herMac, hisMac)
        hisMac.sharedTrips = ["t2"]
        sync(hisMac, times: 1)
        herMac.fetch(herMac.shared)
        herMac.syncSharedZone(sending: false)
        hisMac.sharedTrips = ["t1", "t2"]
        sync(hisMac, times: 1)
        XCTAssertTrue(inZone(SyncRecordKey(.mediaItem, "m1")))
        // The app reads the zone twice: the same copies come once more.
        for key in Self.onHisSide {
            let name = SyncRecordName.make(type: key.type, id: key.id)
            let row = try XCTUnwrap(sharedZone.record(type: key.type, recordName: name))
            hisMac.shared.coordinator.fetched(row, recordName: name, systemFields: nil)
        }
        herMac.shared.driver.send()
        sync(hisMac, herMac)
        XCTAssertEqual(missing(on: hisMac), [])
    }

    /// The photo's removal reached the zone, its answer did not, and the trip
    /// is shared again. If the removal never went out, she knows nothing of
    /// it, and what she then deletes is deleted by hand.
    func testSharedAgainBeforeTheRemovalWasAnswered() throws {
        for wentOut in [true, false] {
            setUp()
            let hisMac = try his(.mac, Self.hisLibrary), herMac = try her(.mac)
            sharedWithHerWords(herMac, hisMac)
            hisMac.sharedTrips = ["t2"]
            hisMac.syncSharedZone(sending: false)
            if wentOut {
                for case .delete(let type, let name, _) in hisMac.shared.coordinator.outgoingBatch(now: Date()) {
                    XCTAssertTrue(sharedZone.delete(type, recordName: name))
                }
                XCTAssertFalse(inZone(SyncRecordKey(.mediaItem, "m1")))
                herMac.fetch(herMac.shared)
                herMac.syncSharedZone(sending: false)
            }
            hisMac.sharedTrips = ["t1", "t2"]
            hisMac.syncSharedZone(sending: false)
            sync(hisMac, times: 2)
            XCTAssertTrue(inZone(SyncRecordKey(.mediaItem, "m1")))
            if !wentOut { herMac.local.applyDeletion(SyncRecordKey(.memory, "w")) }
            if wentOut { herMac.shared.driver.send() }
            sync(herMac, hisMac)
            if wentOut {
                XCTAssertFalse(inZone(SyncRecordKey(.memory, "w")))
                XCTAssertEqual(missing(on: hisMac), [])
            } else {
                XCTAssertFalse(hisMac.has(.memory, "w"))
            }
        }
    }

    // MARK: The other way round

    /// What he wrote leaves her devices with his photo, as before.
    func testHisWordsLeaveHerMac() throws {
        let hisMac = try his(.mac, Self.hisLibrary), herMac = try her(.mac)
        sharedWithHerWords(herMac, hisMac)
        hisMac.sharedTrips = ["t2"]
        sync(hisMac, herMac)
        XCTAssertFalse(herMac.has(.memory, "own"))
        XCTAssertFalse(herMac.has(.trip, "t1"))
        XCTAssertTrue(hisMac.has(.memory, "own"))
    }
}

private extension SyncOwnership {
    var isPerAccount: Bool { if case .perAccount = self { true } else { false } }
}
