import Foundation
import XCTest
@testable import MomentsCore

/// The owner on two or more devices and the partner on one, each joined to
/// their own zone as the app joins them; also the other way round, the
/// invited person on two devices.
final class ReshareOwnWordsTests: XCTestCase {
    private typealias F = SyncFixtures

    private final class App {
        let isOwner: Bool, isPhone: Bool, local: InMemorySyncLocalStore, root = F.temporaryFolder().appendingPathComponent("account", isDirectory: true)
        var trips: Set<String> = ["t0", "t1"]
        private(set) var shared: SyncCoordinator!, own: SyncCoordinator!
        private(set) var sharedLink: InMemorySyncDriver!, ownLink: InMemorySyncDriver!
        private var writers: [PhoneSyncWriter] = []
        private var board = PlaceBoard()
        private let zones: (shared: InMemorySyncServer, own: InMemorySyncServer)

        init(isOwner: Bool, isPhone: Bool = false, _ sharedZone: InMemorySyncServer, _ ownZone: InMemorySyncServer, _ rows: [SyncRecord] = []) throws {
            self.isOwner = isOwner
            self.isPhone = isPhone
            local = InMemorySyncLocalStore(rows)
            local.deletesAlongAsTheAppDoes = true
            local.keepsOwnMemoriesWithoutPhoto = true
            zones = (sharedZone, ownZone)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try choose(trips)
            try open(sharedToken: 0, ownToken: 0)
        }

        deinit { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

        func choose(_ trips: Set<String>) throws {
            self.trips = trips
            try SyncStateStore(folder: root).saveSettings(.init(scope: .selectedTrips(trips), role: isOwner ? .owner : .participant))
        }

        private func open(sharedToken: Int, ownToken: Int) throws {
            let accounts = isOwner ? SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount)
                : SyncAccountMap(currentAccountID: F.partnerAccount, partnerAccountID: F.ownerAccount)
            let one = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: root.appendingPathComponent("shared")),
                                      database: isOwner ? .privateDatabase : .sharedDatabase, space: .shared, local: local)
            let two = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: root.appendingPathComponent("own")),
                                      database: .privateDatabase, space: .own, local: local)
            one.otherZonesHold = { [unowned two] (key: SyncRecordKey) -> Bool in two.isInZone(key) }
            two.otherZonesHold = { [unowned one] (key: SyncRecordKey) -> Bool in one.isInZone(key) }
            one.ownZoneVersion = { [unowned two] (key: SyncRecordKey) -> SyncRecord? in two.state.base(for: key) }
            one.ownZoneDropped = { [unowned two] (key: SyncRecordKey) -> Bool in two.hasDropped(key) }
            if isOwner {
                SyncCoordinator.join(shared: one, own: two)
            } else {
                board = PlaceBoard()
                [one, two].forEach(board.attach)
            }
            sharedLink = InMemorySyncDriver(coordinator: one, server: zones.shared, token: sharedToken)
            ownLink = InMemorySyncDriver(coordinator: two, server: zones.own, token: ownToken)
            (shared, own) = (one, two)
            guard isPhone else { return }
            writers = [PhoneSyncWriter(coordinator: one, zone: .shared), PhoneSyncWriter(coordinator: two, zone: .own(belongs: { [unowned self] (record: SyncRecord) -> Bool in
                OwnZoneScope(accounts: accounts, othersTrips: []).verdict(for: record) { self.local.record(for: $0) } == .belongs
            }))]
        }

        /// The app is gone and opened again. `fromStart`: it lists the shared zone anew.
        func reopen(fromStart: Bool = false) throws {
            try shared.flush(force: true)
            try own.flush(force: true)
            try open(sharedToken: fromStart ? 0 : sharedLink.token, ownToken: ownLink.token)
        }

        /// The app ends at once: the library is saved, or still the `earlier`
        /// one, and nothing of the shared zone's progress since its last save.
        func crash(sharedToken: Int, earlier: [SyncRecord]? = nil) throws {
            if let earlier {
                Array(local.records.keys).forEach(local.remove)
                earlier.forEach(local.write)
            }
            try own.flush(force: true)
            try open(sharedToken: sharedToken, ownToken: ownLink.token)
        }

        func fetchShared() { sharedLink.fetch(); shared.settleDroppedAfterFetch { (_: SyncRecord) -> Bool in false } }
        func fetchOwn() { ownLink.fetch(); own.settleDroppedAfterFetch { (_: SyncRecord) -> Bool in false } }

        func pass() {
            shared.takeOverTheirCopies()
            if isPhone { return writers.forEach { $0.catchUp(localRecords: Array(local.records.values)) } }
            var rows = Array(local.records.values)
            let theirs = Set(rows.filter { $0.type == .trip && shared.isInZone($0.key) }.map(\.id))
            let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(isOwner ? trips : theirs), records: rows)
            shared.releaseHolds(outside: keys)
            shared.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
            rows = Array(local.records.values)
            let ownKeys = OwnZoneScope(accounts: own.accounts, othersTrips: isOwner ? [] : theirs).includedKeys(records: rows)
            own.releaseHolds(outside: ownKeys)
            own.updateSharedKeys(ownKeys)
            own.reconcile(localRecords: rows.filter { ownKeys.contains($0.key) })
        }

        func sync(ownFirst: Bool = true) {
            board.beginPass()
            defer { board.endPass() }
            if ownFirst { fetchOwn(); fetchShared() } else { fetchShared(); fetchOwn() }
            pass(); ownLink.send(); sharedLink.send()
        }

        func text(_ id: String) -> String? { local.record(for: SyncRecordKey(.memory, id))?.string("text") }
        private var photo: SyncRecord? { local.record(for: SyncRecordKey(.mediaItem, "f")) }
        var photoOwner: SyncAuthorRole? { photo.map { shared.accounts.role(of: $0.string("ownerAccountID")) } }
        var hasOwnPhoto: Bool { photoOwner == .me }
        var hasTheirPhoto: Bool { photoOwner == .partner }

        /// Into Recently Deleted, and out of it for good.
        func trash(_ id: String) {
            guard var photo = local.record(for: SyncRecordKey(.mediaItem, id)) else { return }
            photo["deletedAt"] = .date(F.at(60))
            photo["updatedAt"] = .date(F.at(60))
            local.write(photo)
        }
        func purge(_ id: String) {
            let gone = Set(local.records.values.filter { $0.id == id || $0.string("mediaID") == id }.map(\.key))
            gone.forEach(local.remove)
            writers.forEach { $0.saved([], deleted: gone) }
        }
    }

    private var sharedZone = InMemorySyncServer(), ownZone = InMemorySyncServer()

    /// `invited`: the two devices are the invited person's, the one the owner's.
    private func world(invited: Bool = false, phone: Bool = false) throws -> (mine: [App], partner: App) {
        sharedZone = InMemorySyncServer(); ownZone = InMemorySyncServer()
        let shared = [F.trip("t0"), F.trip("t1"), F.media("a", trip: "t0"), F.media("b", trip: "t1")]
        let ownersZone = InMemorySyncServer()
        let mine = try (0..<2).map { (index: Int) -> App in
            let rows: [SyncRecord] = index == 0 ? [F.trip("private")] + (invited ? [] : shared) : []
            return try App(isOwner: !invited, isPhone: phone && index == 1, sharedZone, ownZone, rows)
        }
        let partner = try App(isOwner: invited, sharedZone, ownersZone, invited ? shared : [])
        settle([partner] + mine + [partner])
        return (mine, partner)
    }

    private func settle(_ apps: [App], ownFirst: Bool = true) { for _ in 0..<5 { for app in apps { app.sync(ownFirst: ownFirst) } } }

    private struct Order: CustomStringConvertible {
        var invited = false, phone = false, ownFirst = true
        var description: String { "invited \(invited), phone \(phone), own zone first \(ownFirst)" }
        static let all: [Order] = [false, true].flatMap { (invited: Bool) -> [Order] in
            [false, true].flatMap { (phone: Bool) -> [Order] in
                [true, false].map { Order(invited: invited, phone: phone, ownFirst: $0) }
            }
        }
    }

    /// This person has the file with their words in a private chapter, and the
    /// other person has shared the same file with theirs.
    private func sameFile(_ order: Order, theirTrip: String = "t0", imported: Bool = true, day: String = "2023-11-14") throws -> (mine: [App], partner: App) {
        let (mine, partner) = try world(invited: order.invited, phone: order.phone)
        if imported { for app in [mine[0], partner] { app.local.ownImports = ["f"] } }
        mine[0].local.write(F.media("f", trip: "private", day: day))
        mine[0].local.write(F.memory("mine", media: "f", text: "my words"))
        settle(mine + [partner], ownFirst: order.ownFirst)
        partner.local.write(F.media("f", trip: theirTrip, day: day))
        partner.local.write(F.memory("theirs", media: "f", text: "their words"))
        settle(mine + [partner], ownFirst: order.ownFirst)
        XCTAssertNotNil(sharedZone.records(of: .mediaItem).first { $0.id == "f" }, "\(order)")
        XCTAssertNil(partner.text("mine"), "\(order)")
        XCTAssertEqual(mine[1].text("mine"), "my words", "\(order)")
        XCTAssertTrue(mine[1].hasOwnPhoto, "\(order)")
        return (mine, partner)
    }

    /// The first device puts its copy into a shared chapter; the other is asleep.
    private func share(_ app: App, _ order: Order) {
        var moved = F.media("f", trip: "t1")
        moved["updatedAt"] = .date(F.at(50))
        app.local.write(moved)
        settle([app], ownFirst: order.ownFirst)
    }

    func testMyWordsAndTheirsStayOnMyOtherDeviceWhenTheSameFileBecomesOnePhoto() throws {
        for order in Order.all {
            for (theirTrip, sharedZoneOnly) in [("t0", false), ("t1", false), ("t0", true)] {
                let (mine, partner) = try sameFile(order, theirTrip: theirTrip)
                share(mine[0], order)
                if sharedZoneOnly {
                    // The own zone cannot be read yet: passes go on meanwhile.
                    for _ in 0..<2 { mine[1].fetchShared(); mine[1].pass(); mine[1].sharedLink.send() }
                    XCTAssertNotNil(sharedZone.records(of: .memory).first { $0.id == "mine" }, "\(order)")
                }
                settle(mine + [partner], ownFirst: order.ownFirst)
                for app in mine + [partner] {
                    XCTAssertEqual(app.text("mine"), "my words", "\(order)")
                    XCTAssertEqual(app.text("theirs"), "their words", "\(order)")
                }
                for app in mine { XCTAssertTrue(app.hasTheirPhoto, "\(order)") }
                XCTAssertTrue(partner.hasOwnPhoto, "\(order)")
                XCTAssertTrue(ownZone.records(of: .mediaItem).allSatisfy { $0.id != "f" }, "\(order)")
            }
        }
    }

    func testTheOtherCopyIsRememberedWhileTheAppIsClosed() throws {
        for order in Order.all {
            let (mine, partner) = try sameFile(order)
            try mine[1].reopen()
            share(mine[0], order)
            // The own zone tells of it first, and the app is closed again
            // before the shared zone has said anything.
            mine[1].fetchOwn()
            try mine[1].reopen()
            XCTAssertNotNil(mine[1].photoOwner, "\(order)")
            mine[1].pass()
            try mine[1].reopen()
            settle(mine + [partner], ownFirst: order.ownFirst)
            for app in mine + [partner] {
                XCTAssertEqual(app.text("mine"), "my words", "\(order)")
                XCTAssertEqual(app.text("theirs"), "their words", "\(order)")
                XCTAssertNotNil(app.photoOwner, "\(order)")
            }
        }
    }

    func testMyWordsStayWithoutThePictureWhenTheOtherPersonTakesItBack() throws {
        for order in Order.all {
            for remembered in [false, true] {
                // With the file imported here the picture would stay, as before.
                let (mine, partner) = try sameFile(order, imported: false)
                share(mine[0], order)
                if remembered { mine[1].fetchShared() }
                settle([partner, mine[0]], ownFirst: order.ownFirst)
                partner.trash("f")
                partner.purge("f")
                settle([partner, mine[0]], ownFirst: order.ownFirst)
                XCTAssertNil(sharedZone.records(of: .mediaItem).first { $0.id == "f" }, "\(order)")
                try mine[1].reopen()
                settle(mine + [partner], ownFirst: order.ownFirst)
                for app in mine {
                    XCTAssertEqual(app.text("mine"), "my words", "\(order) \(remembered)")
                    XCTAssertNil(app.photoOwner, "\(order) \(remembered)")
                }
            }
        }
    }

    func testAPhotoDeletedByHandOnBothDevicesStaysAway() throws {
        for order in Order.all {
            let (mine, partner) = try sameFile(order)
            for app in mine { app.trash("f") }
            settle(mine + [partner], ownFirst: order.ownFirst)
            for app in mine { app.purge("f") }
            settle(mine + [partner], ownFirst: order.ownFirst)
            try mine.forEach { try $0.reopen() }
            settle(mine + [partner], ownFirst: order.ownFirst)
            for app in mine {
                XCTAssertNil(app.photoOwner, "\(order)")
                XCTAssertNil(app.text("mine"), "\(order)")
            }
            XCTAssertTrue(partner.hasOwnPhoto, "\(order)")
            XCTAssertNil(partner.text("mine"), "\(order)")
            XCTAssertEqual(partner.text("theirs"), "their words", "\(order)")
        }
    }

    func testAPhotoDeletedByHandOnOneDeviceGoesFromTheOther() throws {
        for order in Order.all {
            let (mine, partner) = try sameFile(order)
            mine[0].trash("f")
            settle(mine + [partner], ownFirst: order.ownFirst)
            mine[0].purge("f")
            settle(mine + [partner], ownFirst: order.ownFirst)
            for app in mine { XCTAssertNil(app.photoOwner, "\(order)") }
            XCTAssertNil(partner.text("mine"), "\(order)")
        }
    }

    /// The other device slept through all of it, and has private words that
    /// were never sent. Whether the photo was shared or deleted cannot be told
    /// apart there, so they go out only once they are changed.
    func testWordsWrittenOnThePrivatePhotoStayUntilTheyAreChanged() throws {
        for order in Order.all {
            for deleted in [false, true] {
                let (mine, partner) = try sameFile(order)
                mine[1].local.write(F.memory("late", media: "f", text: "late words", at: 20))
                if deleted {
                    mine[0].trash("f")
                    mine[0].purge("f")
                    settle([mine[0]], ownFirst: order.ownFirst)
                } else {
                    share(mine[0], order)
                }
                settle(mine + [partner], ownFirst: order.ownFirst)
                try mine[1].reopen()
                settle(mine + [partner], ownFirst: order.ownFirst)
                XCTAssertEqual(mine[1].text("late"), "late words", "\(order) \(deleted)")
                XCTAssertEqual(partner.text("late"), nil, "\(order) \(deleted)")
                let later = Date().timeIntervalSince(F.at(0)) + 60
                mine[1].local.write(F.memory("late", media: "f", text: "changed since", at: later))
                settle(mine + [partner], ownFirst: order.ownFirst)
                XCTAssertEqual(partner.text("late"), "changed since", "\(order) \(deleted)")
                XCTAssertEqual(partner.text("mine"), deleted ? nil : "my words", "\(order) \(deleted)")
            }
        }
    }

    /// Words written later on what is by then an ordinary shared photo say
    /// nothing about the private ones; nor does the photo coming back.
    func testPrivateWordsStayWhateverIsWrittenLater() throws {
        for order in Order.all {
            let (mine, partner) = try sameFile(order)
            mine[1].local.write(F.memory("late", media: "f", text: "late words", at: 20))
            mine[0].trash("f")
            mine[0].purge("f")
            settle([mine[0]], ownFirst: order.ownFirst)
            settle([mine[1], partner], ownFirst: order.ownFirst)
            XCTAssertTrue(mine[1].hasTheirPhoto, "\(order)")
            let later = Date().timeIntervalSince(F.at(0)) + 60
            var new = F.memory("new", media: "f", text: "new words", at: later)
            new["createdAt"] = .date(F.at(later))
            mine[1].local.write(new)
            settle(mine + [partner], ownFirst: order.ownFirst)
            XCTAssertEqual(partner.text("new"), "new words", "\(order)")
            XCTAssertNil(partner.text("late"), "\(order)")
            try mine[1].reopen()
            // Taken back, and shared again. Only this device knows what it
            // holds back: words that reached the first one through the own
            // zone meanwhile would go out from there (rare, a known limit).
            partner.trash("f")
            partner.purge("f")
            settle([mine[1], partner], ownFirst: order.ownFirst)
            partner.local.write(F.media("f", trip: "t0"))
            settle([mine[1], partner], ownFirst: order.ownFirst)
            XCTAssertNil(partner.text("late"), "\(order)")
            XCTAssertEqual(mine[1].text("late"), "late words", "\(order)")
        }
    }

    /// While this device sleeps, the private photo is deleted on the other
    /// one and words are written there on the other person's, now shared.
    func testWordsWrittenElsewhereOnTheirPhotoLetNoPrivateOnesOut() throws {
        for order in Order.all {
            let (mine, partner) = try sameFile(order, imported: false)
            mine[1].local.write(F.memory("late", media: "f", text: "late words", at: 20))
            mine[0].trash("f")
            mine[0].purge("f")
            settle([mine[0], partner], ownFirst: order.ownFirst)
            var changed = F.media("f", trip: "t1")
            changed["updatedAt"] = .date(F.at(70))
            partner.local.write(changed)
            settle([partner, mine[0]], ownFirst: order.ownFirst)
            XCTAssertTrue(mine[0].hasTheirPhoto, "\(order)")
            mine[0].local.write(F.memory("hello", media: "f", text: "hello", at: 80))
            settle(mine + [partner], ownFirst: order.ownFirst)
            XCTAssertEqual(partner.text("hello"), "hello", "\(order)")
            XCTAssertNil(partner.text("late"), "\(order)")
            XCTAssertEqual(mine[1].text("late"), "late words", "\(order)")
        }
    }

    func testWordsSharedOnceComeBackWithTheChapterButPrivateOnesDoNot() throws {
        for ownFirst in [true, false] {
            let order = Order(ownFirst: ownFirst)
            let (mine, partner) = try sameFile(order)
            mine[1].local.write(F.memory("late", media: "f", text: "late words", at: 20))
            share(mine[0], order)
            settle(mine + [partner], ownFirst: ownFirst)
            // Only the device that held the photo in private goes on, so
            // that nobody else sends the words back.
            try mine[1].choose([])
            settle([mine[1], partner], ownFirst: ownFirst)
            // The zone no longer has the words either, as far as is known here.
            let key = SyncRecordKey(.memory, "mine")
            mine[1].shared.state.removeBase(key)
            XCTAssertFalse(mine[1].shared.isInZone(key), "\(order)")
            XCTAssertEqual(mine[1].text("mine"), "my words", "\(order)")
            try mine[1].reopen()
            try mine[1].choose(["t0", "t1"])
            settle([mine[1], partner], ownFirst: ownFirst)
            XCTAssertTrue(mine[1].shared.isInZone(key), "\(order)")
            XCTAssertEqual(partner.text("mine"), "my words", "\(order)")
            XCTAssertNil(partner.text("late"), "\(order)")
        }
    }

    func testTheAppEndingWhileThePhotoBecomesTheirsChangesNothing() throws {
        for order in Order.all {
            for deleted in [false, true] {
                for librarySaved in [false, true] {
                    let name = "\(order), deleted \(deleted), library saved \(librarySaved)"
                    let (mine, partner) = try sameFile(order)
                    mine[1].local.write(F.memory("late", media: "f", text: "late words", at: 20))
                    if deleted {
                        mine[0].trash("f")
                        mine[0].purge("f")
                        settle([mine[0]], ownFirst: order.ownFirst)
                    } else {
                        share(mine[0], order)
                    }
                    mine[1].fetchOwn()
                    try mine[1].reopen()
                    let token = mine[1].sharedLink.token, earlier = Array(mine[1].local.records.values)
                    mine[1].shared.takeOverTheirCopies()
                    XCTAssertTrue(mine[1].hasTheirPhoto, name)
                    try mine[1].crash(sharedToken: token, earlier: librarySaved ? nil : earlier)
                    settle([mine[1]] + mine + [partner], ownFirst: order.ownFirst)
                    XCTAssertTrue(mine[1].hasTheirPhoto, name)
                    XCTAssertTrue(mine[1].shared.isInZone(SyncRecordKey(.mediaItem, "f")), name)
                    XCTAssertEqual(mine[1].text("late"), "late words", name)
                    XCTAssertEqual(partner.text("late"), nil, name)
                    XCTAssertEqual(mine[1].text("mine"), deleted ? nil : "my words", name)
                }
            }
        }
    }

    func testARestoreKeepsWhatHoldsPrivateWordsBack() throws {
        let root = F.temporaryFolder(), account = root.appendingPathComponent("account-one", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: account, withIntermediateDirectories: true)
        try SyncStateStore(folder: account).saveSettings(.init(scope: .selectedTrips(["t0"]), role: .owner))
        let engine = SyncStateStore.engineFolder(accountFolder: account, role: .owner)
        func copy(_ id: String, takenAt: Date?) -> (SyncRecordKey, SyncStateStore.TheirCopy) {
            let record = F.media(id, trip: "t0")
            return (record.key, .init(record: record, recordName: id, takenAt: takenAt, isLanding: takenAt != nil))
        }
        let copies = [copy("waits", takenAt: nil), copy("held", takenAt: F.at(1))]
        try SyncStateStore(folder: engine).saveTheirCopies(Dictionary(uniqueKeysWithValues: copies))
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: F.at(9))
        let left = try SyncStateStore(folder: engine).loadTheirCopies()
        XCTAssertEqual(left.keys.map(\.id), ["held"])
        XCTAssertEqual(left.values.map(\.isLanding), [false])
        XCTAssertEqual(left.values.map(\.takenAt), [F.at(1)])
    }

    /// The other way round: taken out of the share here, and the other person
    /// shares the same file before that has gone out from everywhere.
    func testWordsTakenOutOfTheShareStayOutWhenTheOtherPersonSharesTheSameFile() throws {
        for order in Order.all {
            for asleep in [false, true] {
                let (mine, partner) = try world(invited: order.invited, phone: order.phone), all = mine + [partner]
                mine[0].local.write(F.media("f", trip: "t1"))
                mine[0].local.write(F.memory("mine", media: "f", text: "my words"))
                settle(all, ownFirst: order.ownFirst)
                XCTAssertEqual(partner.text("mine"), "my words", "\(order)")
                var moved = F.media("f", trip: "private")
                moved["updatedAt"] = .date(F.at(50))
                mine[0].local.write(moved)
                settle(asleep ? [mine[0], partner] : all, ownFirst: order.ownFirst)
                partner.local.write(F.media("f", trip: "t0"))
                partner.local.write(F.memory("theirs", media: "f", text: "their words"))
                settle([partner], ownFirst: order.ownFirst)
                settle(all, ownFirst: order.ownFirst)
                XCTAssertNil(sharedZone.records(of: .memory).first { $0.id == "mine" }, "\(order) \(asleep)")
                for app in mine {
                    XCTAssertEqual(app.text("mine"), "my words", "\(order) \(asleep)")
                    XCTAssertTrue(app.hasOwnPhoto, "\(order) \(asleep)")
                }
            }
        }
    }

    /// This device takes its copy out late, when the zone's is theirs already:
    /// it hears so from a read by name, before any fetch.
    func testALateRemovalOfMyCopyLeavesTheirsInTheShare() throws {
        for order in Order.all {
            for readFirst in [true, false] {
                let (mine, partner) = try world(invited: order.invited, phone: order.phone), all = mine + [partner]
                mine[1].shared.readsBeforeRemoving = true
                mine[0].local.write(F.media("f", trip: "t1"))
                mine[0].local.write(F.memory("mine", media: "f", text: "my words"))
                settle(all, ownFirst: order.ownFirst)
                var moved = F.media("f", trip: "private")
                moved["updatedAt"] = .date(F.at(50))
                mine[0].local.write(moved)
                settle([mine[0], partner], ownFirst: order.ownFirst)
                partner.local.write(F.media("f", trip: "t0"))
                settle([partner], ownFirst: order.ownFirst)
                mine[1].fetchOwn()
                mine[1].pass()
                if !order.phone { XCTAssertEqual(mine[1].shared.pending.pending(SyncRecordKey(.mediaItem, "f"))?.operation, .delete, "\(order)") }
                if !readFirst { mine[1].fetchShared() }
                mine[1].sharedLink.send()
                XCTAssertEqual(sharedZone.records(of: .mediaItem).first { $0.id == "f" }?.string("tripID"), "t0", "\(order) \(readFirst)")
                settle(all, ownFirst: order.ownFirst)
                XCTAssertEqual(sharedZone.records(of: .mediaItem).first { $0.id == "f" }?.string("tripID"), "t0", "\(order) \(readFirst)")
                XCTAssertNil(sharedZone.records(of: .memory).first { $0.id == "mine" }, "\(order) \(readFirst)")
                for app in mine {
                    XCTAssertEqual(app.text("mine"), "my words", "\(order) \(readFirst)")
                    XCTAssertTrue(app.hasOwnPhoto, "\(order) \(readFirst)")
                }
            }
        }
    }

    /// Names typed on the private photo are as private as the words.
    func testTagsAndChaptersPutOnThePrivatePhotoStay() throws {
        for order in Order.all {
            let (mine, partner) = try sameFile(order)
            for row in [F.tag("secret", name: "Secret"), F.mediaTag(media: "f", tag: "secret"),
                        F.group("hidden", name: "Hidden"), F.groupItem(group: "hidden", media: "f"),
                        F.tag("both", name: "Both"), F.mediaTag(media: "f", tag: "both"), F.mediaTag(media: "b", tag: "both")] {
                mine[1].local.write(row)
            }
            mine[0].trash("f")
            mine[0].purge("f")
            settle([mine[0]], ownFirst: order.ownFirst)
            settle([mine[1], partner], ownFirst: order.ownFirst)
            XCTAssertTrue(mine[1].hasTheirPhoto, "\(order)")
            let names = (sharedZone.records(of: .tag) + sharedZone.records(of: .userGroup)).map(\.id)
            XCTAssertFalse(names.contains("secret"), "\(order)")
            XCTAssertFalse(names.contains("hidden"), "\(order)")
            if !order.phone, !order.invited { XCTAssertTrue(names.contains("both"), "\(order)") }
            XCTAssertNotNil(mine[1].local.record(for: SyncRecordKey(.tag, "secret")), "\(order)")
        }
    }

    private func note(_ type: SyncRecordType, _ id: String, from source: String? = nil, day: String = "2023-11-14") -> SyncRecord {
        var record = SyncRecord(type: type, id: id)
        record["text"] = .string("private")
        record["authorAccountID"] = .string(SyncAccountMap.localAlias)
        record["createdAt"] = .date(F.at(20))
        record["updatedAt"] = .date(F.at(20))
        if type == .photoNote {
            record["mediaID"] = .reference("f")
        } else {
            record["scopeRaw"] = .string("day")
            record["scopeKey"] = .string(day)
        }
        if let source { record["sourceNoteID"] = .reference(source) }
        return record
    }

    /// A note about a day or a place can be made from one on the photo.
    func testNotesMadeFromOneOnThePrivatePhotoStay() throws {
        for order in Order.all {
            let (mine, partner) = try sameFile(order)
            let rows = [note(.photoNote, "n"), note(.collectionMemory, "day", from: "n"), note(.collectionMemory, "plain")]
            for row in rows { mine[1].local.write(row) }
            mine[0].trash("f")
            mine[0].purge("f")
            settle([mine[0]], ownFirst: order.ownFirst)
            settle([mine[1], partner], ownFirst: order.ownFirst)
            XCTAssertTrue(mine[1].hasTheirPhoto, "\(order)")
            XCTAssertTrue(sharedZone.records(of: .photoNote).isEmpty, "\(order)")
            // The one about the day itself goes with any photo of that day.
            XCTAssertEqual(sharedZone.records(of: .collectionMemory).map(\.id), ["plain"], "\(order)")
            XCTAssertNotNil(mine[1].local.record(for: SyncRecordKey(.collectionMemory, "day")), "\(order)")
        }
    }

    /// The photo's own note goes with it when it is deleted for good; the one
    /// about the day, made from it, stays and must not tell of it.
    func testADayNoteWhoseSourceWentWithThePhotoStays() throws {
        for order in Order.all {
            let (mine, partner) = try sameFile(order, day: "2023-12-24")
            for row in [note(.photoNote, "n"), note(.collectionMemory, "day", from: "n", day: "2023-12-24")] { mine[0].local.write(row) }
            settle(mine + [partner], ownFirst: order.ownFirst)
            XCTAssertNotNil(mine[1].local.record(for: SyncRecordKey(.collectionMemory, "day")), "\(order)")
            mine[0].trash("f")
            mine[0].purge("f")
            settle([mine[0]], ownFirst: order.ownFirst)
            settle([mine[1], partner], ownFirst: order.ownFirst)
            XCTAssertTrue(mine[1].hasTheirPhoto, "\(order)")
            try mine[1].reopen()
            settle(mine + [partner], ownFirst: order.ownFirst)
            XCTAssertNil(mine[1].local.record(for: SyncRecordKey(.photoNote, "n")), "\(order)")
            XCTAssertNotNil(mine[1].local.record(for: SyncRecordKey(.collectionMemory, "day")), "\(order)")
            XCTAssertTrue(sharedZone.records(of: .collectionMemory).isEmpty, "\(order)")
            XCTAssertNil(mine[0].photoOwner, "deleted by hand there: \(order)")
        }
    }

    /// Taken out of the share, shared again with theirs, and taken back by
    /// them, while this device stays open: it must not take the words out.
    func testMyWordsStayEverywhereWhenThePhotoWasMineInTheShareBefore() throws {
        for order in Order.all {
            let (mine, partner) = try world(invited: order.invited, phone: order.phone), all = mine + [partner]
            mine[0].local.write(F.media("f", trip: "t1"))
            mine[0].local.write(F.memory("mine", media: "f", text: "my words"))
            settle(all, ownFirst: order.ownFirst)
            var moved = F.media("f", trip: "private")
            moved["updatedAt"] = .date(F.at(50))
            mine[0].local.write(moved)
            settle([mine[0], partner], ownFirst: order.ownFirst)
            partner.local.write(F.media("f", trip: "t0"))
            settle([partner], ownFirst: order.ownFirst)
            mine[1].fetchOwn()
            mine[1].pass()
            mine[1].fetchShared()
            settle(all, ownFirst: order.ownFirst)
            XCTAssertTrue(mine[1].hasOwnPhoto, "\(order)")
            moved = F.media("f", trip: "t0")
            moved["updatedAt"] = .date(F.at(70))
            mine[0].local.write(moved)
            settle(all, ownFirst: order.ownFirst)
            for app in mine { XCTAssertTrue(app.hasTheirPhoto, "\(order)") }
            partner.trash("f")
            partner.purge("f")
            settle(all, ownFirst: order.ownFirst)
            for app in mine {
                XCTAssertNil(app.photoOwner, "\(order)")
                XCTAssertEqual(app.text("mine"), "my words", "\(order)")
            }
        }
    }

    func testMyWordsOnTheirPhotoAreBackWhenTheChapterIsSharedAgain() throws {
        for ownFirst in [true, false] {
            for quick in [true, false] {
                let (mine, partner) = try world(), all = mine + [partner]
                partner.local.write(F.media("p", trip: "t0"))
                settle(all, ownFirst: ownFirst)
                mine[0].local.write(F.memory("mine", media: "p", text: "my words"))
                settle(all, ownFirst: ownFirst)
                XCTAssertEqual(partner.text("mine"), "my words")
                for app in mine { try app.choose(["t1"]) }
                if quick { mine.forEach { $0.sync(ownFirst: ownFirst) } } else { settle(all, ownFirst: ownFirst) }
                for app in mine { XCTAssertEqual(app.text("mine"), "my words", "not shared") }
                for app in mine { try app.choose(["t0", "t1"]) }
                settle(all, ownFirst: ownFirst)
                for app in all { XCTAssertEqual(app.text("mine"), "my words", "own first \(ownFirst), quick \(quick)") }
                for app in all { XCTAssertNotNil(app.local.record(for: SyncRecordKey(.mediaItem, "p")), "own first \(ownFirst), quick \(quick)") }
            }
        }
    }
}
