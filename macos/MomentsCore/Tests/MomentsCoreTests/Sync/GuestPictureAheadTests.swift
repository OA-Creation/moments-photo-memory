import XCTest
@testable import MomentsCore

/// A picture and its photo are two records, and a pass may run between them.
final class GuestPictureAheadTests: XCTestCase {
    private typealias F = SyncFixtures
    private let picture = SyncRecordKey(.previewAsset, "preview:p")
    private let photo = SyncRecordKey(.mediaItem, "p")

    /// One device of the owner `o` or of the guest `g`.
    private final class Device {
        let library = InMemorySyncLocalStore([SyncFixtures.trip("t")]), server = InMemorySyncServer()
        let folder = SyncFixtures.temporaryFolder()
        let view: GuestZoneView, coordinator: SyncCoordinator, driver: InMemorySyncDriver
        let me: String, other: String
        var removed: [String] = []
        var clock = 0.0

        init(_ side: GuestZoneView.Side) throws {
            (me, other) = side == .owner ? ("o", "g") : ("g", "o")
            view = GuestZoneView(library: library, side: side, currentAccountID: me, otherAccountID: other)
            coordinator = SyncCoordinator(
                accounts: SyncAccountMap(currentAccountID: me, partnerAccountID: other), state: try SyncStateStore(folder: folder),
                database: side == .owner ? .privateDatabase : .sharedDatabase, local: view)
            driver = InMemorySyncDriver(coordinator: coordinator, server: server)
            view.zoneVersion = { [weak coordinator] in coordinator?.state.base(for: $0) }
            view.removePicture = { [unowned self] in removed.append($0) }
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        /// As the app's `guestScope`. `rule` off: the scope as it was before.
        func pass(shared: Set<String> = ["t"], rule: Bool = true) {
            clock += 1
            driver.fetch()
            coordinator.zoneIsComplete = true
            var seen = view.visible(library.records.values.sorted { $0.key < $1.key })
            var keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(shared), records: seen)
            let listed = Set(seen.filter { $0.type == .previewAsset }.map(\.key))
            for held in rule ? coordinator.picturesStillInZone(besides: listed, keys: keys) : [] {
                seen.append(held)
                keys.insert(held.key)
            }
            if rule { coordinator.takeOutPicturesLeftBehind(keys: keys) }
            coordinator.reconcileSharedSnapshot(seen, keys: keys, memoryChanges: nil)
            for read in coordinator.unresolvedExitReads() {
                let there = server.read(read.recordName)
                coordinator.verifiedExit(read, record: there?.record, systemFields: there?.fields)
            }
            driver.send(now: SyncFixtures.at(clock))
        }

        func arrives(_ record: SyncRecord) {
            _ = server.save(record, recordName: SyncRecordName.make(type: record.type, id: record.id), systemFields: nil)
        }
        func has(_ key: SyncRecordKey) -> Bool { server.read(SyncRecordName.make(type: key.type, id: key.id)) != nil }
    }

    private var preview: SyncRecord {
        var record = SyncRecord(type: .previewAsset, id: "preview:p")
        record["mediaID"] = .reference("p")
        record["updatedAt"] = .date(F.at(0))
        record["preview"] = .asset(SyncAssetRef(sha256: "x", byteCount: 3, pixelWidth: 0, pixelHeight: 0))
        return record
    }

    private func photo(of account: String) -> SyncRecord {
        var record = F.media("p", trip: "t")
        record["ownerAccountID"] = .string(account)
        record["updatedBy"] = .string(account)
        return record
    }

    func testAPictureBeforeItsPhotoIsNeitherForgottenNorDeleted() throws {
        for side in [GuestZoneView.Side.owner, .guest] {
            let device = try Device(side)
            device.pass()
            device.arrives(preview)
            for _ in 0..<3 { device.pass() }
            XCTAssertTrue(device.has(picture), "\(side)")
            XCTAssertTrue(device.coordinator.isInZone(picture), "\(side)")
            XCTAssertEqual(device.removed, [], "\(side)")

            device.arrives(photo(of: device.other))
            for _ in 0..<2 { device.pass() }
            XCTAssertTrue(device.view.isOthersPhotoHere("p"), "\(side)")
            XCTAssertTrue(device.has(picture) && device.coordinator.isInZone(picture), "\(side)")
            XCTAssertEqual(device.removed, [], "\(side)")
        }
    }

    /// Taken back before the photo was ever read: nothing of it stays here.
    func testAPictureWhosePhotoNeverComesGoesWithTheZonesCopy() throws {
        for side in [GuestZoneView.Side.owner, .guest] {
            let device = try Device(side)
            device.pass()
            device.arrives(preview)
            for _ in 0..<2 { device.pass() }
            device.server.delete(.previewAsset, recordName: SyncRecordName.make(type: .previewAsset, id: picture.id))
            device.pass()
            XCTAssertFalse(device.coordinator.isInZone(picture), "\(side)")
            XCTAssertEqual(device.removed, ["p"], "\(side)")
        }
    }

    /// The own zone has a picture of the same photo. This zone's file goes at
    /// once all the same.
    func testAPictureTheZoneTookOutLeavesNoFileThoughAnotherZoneHasOne() throws {
        for side in [GuestZoneView.Side.owner, .guest] {
            let device = try Device(side)
            device.library.write(F.trip("private"))
            device.library.write(F.media("p", trip: "private"))
            device.coordinator.otherZonesHold = { [picture, photo] in $0 == picture || $0 == photo }
            device.arrives(preview)
            for _ in 0..<2 { device.pass() }
            XCTAssertEqual(device.removed, [], "\(side)")
            let name = SyncRecordName.make(type: .previewAsset, id: picture.id)
            device.server.delete(.previewAsset, recordName: name)
            device.driver.fetch()
            XCTAssertEqual(device.removed, ["p"], "\(side)")
            XCTAssertNotNil(device.library.record(for: photo))
        }
    }

    /// Whatever the scope says, here that the zone may hold nothing at all.
    func testAGuestNeverDeletesSomebodyElsesPhotoOrPicture() throws {
        for isPhotoKnown in [false, true] {
            let device = try Device(.guest)
            device.pass(rule: false)
            device.arrives(preview)
            if isPhotoKnown { device.arrives(photo(of: "o")) }
            device.pass(rule: false)
            device.library.remove(photo)
            for _ in 0..<2 { device.pass(shared: [], rule: false) }
            for key in [picture, photo] { device.coordinator.localRecordDeleted(key) }
            XCTAssertEqual(device.coordinator.pending.keys(for: .delete), [])
            device.pass(shared: [], rule: false)
            XCTAssertTrue(device.has(picture))
            XCTAssertEqual(device.has(photo), isPhotoKnown)
        }
    }

    /// One's own still goes, on both sides.
    func testOnesOwnPhotoTakesItsPictureAlong() throws {
        for side in [GuestZoneView.Side.owner, .guest] {
            for isDeleted in [false, true] {
                let device = try Device(side)
                if side == .guest { device.arrives(F.trip("t")) }
                device.pass()
                device.library.write(photo(of: SyncAccountMap.localAlias))
                device.view.madePicture = { [preview] in $0 == "p" ? preview : nil }
                for _ in 0..<2 { device.pass() }
                XCTAssertTrue(device.has(photo) && device.has(picture), "\(side)")
                device.view.madePicture = { _ in nil }
                if isDeleted { device.library.remove(photo) } else { device.library.write(F.media("p", trip: "private")) }
                for _ in 0..<3 { device.pass() }
                XCTAssertFalse(device.has(photo) || device.has(picture), "\(side), \(isDeleted)")
            }
        }
    }

    /// The own zone as this device last read it: once in every pass.
    private final class OwnZone {
        var photo: SyncRecord?, reads = 0, isUnread = false, knowsOnlyPart = false, missesUnknown = false

        func join(_ device: Device, photo key: SyncRecordKey) {
            device.coordinator.ownZone = .init(
                version: { [self] in $0 == key ? photo : nil },
                completedReads: { [self] in reads }, knowsOnlyPart: { [unowned self] in knowsOnlyPart })
            device.coordinator.ownZone?.isUnread = { [self] in isUnread && $0 == key }
            device.coordinator.ownZone?.missesUnknownRecords = { [self] in missesUnknown }
        }
    }

    /// A device of this person's, launched and up to date, gets a picture that
    /// another device of theirs sent.
    private func ownPictureArrives(_ side: GuestZoneView.Side, here: SyncRecord?) throws -> (device: Device, own: OwnZone) {
        let device = try Device(side), own = OwnZone()
        own.join(device, photo: photo)
        own.photo = here
        device.view.isSentByMe = { [picture] in $0 == picture }
        if side == .guest { device.arrives(F.trip("t")) }
        device.library.write(F.trip("private"))
        if let here { device.library.write(here) }
        own.reads = 3
        device.pass()
        device.arrives(preview)
        return (device, own)
    }

    /// The photo's row never got into the zone, or another device took it out
    /// before the picture went up. Deleted or made private, the photo has no
    /// picture there either.
    func testOnesOwnPictureWithoutItsPhotoGoes() throws {
        for side in [GuestZoneView.Side.owner, .guest] {
            for here in [nil, F.media("p", trip: "private")] {
                let (device, own) = try ownPictureArrives(side, here: here)
                for _ in 0..<4 { device.pass(); own.reads += 1 }
                XCTAssertFalse(device.has(photo) || device.has(picture), "\(side), \(here == nil)")
            }
        }
    }

    /// New, or moved into the chapter on another device: the own zone names
    /// the photo or its move only in the first read after the picture came.
    func testOnesOwnPictureStaysWhileItsPhotoIsOnTheWay() throws {
        for side in [GuestZoneView.Side.owner, .guest] {
            for here in [nil, F.media("p", trip: "private")] {
                let (device, own) = try ownPictureArrives(side, here: here)
                device.pass()
                own.reads += 1
                device.pass()
                XCTAssertTrue(device.has(picture), "\(side), \(here == nil)")
                own.reads += 1
                own.photo = photo(of: SyncAccountMap.localAlias)
                // The library may follow later than the own zone's record.
                for _ in 0..<3 { device.pass(); own.reads += 1 }
                XCTAssertTrue(device.has(picture) && device.coordinator.isInZone(picture), "\(side), \(here == nil)")
                XCTAssertEqual(device.removed, [], "\(side), \(here == nil)")
            }
        }
    }

    /// Without a full answer from the own zone nothing is taken for gone.
    func testOnesOwnPictureStaysWhileTheOwnZoneIsNotKnown() throws {
        let spoils: [(OwnZone) -> Void] = [{ $0.isUnread = true }, { $0.knowsOnlyPart = true }, { $0.missesUnknown = true }]
        for side in [GuestZoneView.Side.owner, .guest] {
            for (index, spoil) in spoils.enumerated() {
                let (device, own) = try ownPictureArrives(side, here: nil)
                spoil(own)
                for _ in 0..<4 { device.pass(); own.reads += 1 }
                XCTAssertTrue(device.has(picture) && device.coordinator.isInZone(picture), "\(side), \(index)")
            }
        }
        let (device, _) = try ownPictureArrives(.owner, here: nil)
        for _ in 0..<4 { device.pass() }
        XCTAssertTrue(device.has(picture) && device.coordinator.isInZone(picture))
    }

    /// The same file in two libraries, private here: the other's picture stays.
    func testTheOthersPictureOfAFileOneKeepsPrivateStays() throws {
        let device = try Device(.guest)
        device.library.write(F.trip("private"))
        device.library.write(F.media("p", trip: "private"))
        device.arrives(preview)
        for _ in 0..<3 { device.pass() }
        XCTAssertTrue(device.has(picture))
    }
}
