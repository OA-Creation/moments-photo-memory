import XCTest
@testable import MomentsCore

/// A guest with an iPhone takes back their own photos from the host's zone.
/// The random runs are in ``PhoneGuestZoneModelTests``.
final class PhoneGuestTakeBackTests: XCTestCase {
    private typealias F = SyncFixtures
    private let me = "acct-guest", host = "acct-host"
    private let photo = SyncRecordKey(.mediaItem, "mine")

    /// The guest's own zone. It says what the library does unless told otherwise.
    private final class OwnZone {
        var trips: [String: String?] = [:]
        var lacks = Set<String>(), unread = Set<String>()
        var reads = 1, onlyPart = false, missesUnknown = false
        var isMissing = false, answers = 0, isKnown = true
        /// Whether the next pass reads it.
        var isRead = true
    }

    private final class Device {
        let library: InMemorySyncLocalStore, state: SyncStateStore, view: GuestZoneView
        let coordinator: SyncCoordinator, driver: InMemorySyncDriver, own: OwnZone
        let writer: PhoneSyncWriter?

        init(_ library: InMemorySyncLocalStore, _ server: InMemorySyncServer, _ folder: URL, _ own: OwnZone,
             me: String, host: String, isPhone: Bool = true) throws {
            (self.library, self.own) = (library, own)
            let state = try SyncStateStore(folder: folder)
            view = GuestZoneView(library: library, side: .guest, currentAccountID: me, otherAccountID: host)
            view.zoneVersion = { state.base(for: $0) }
            view.isSentByMe = { state.base(for: $0)?.string("updatedBy") != host }
            coordinator = SyncCoordinator(
                accounts: SyncAccountMap(currentAccountID: me, partnerAccountID: host), state: state, database: .sharedDatabase, local: view)
            coordinator.readsBeforeRemoving = true
            coordinator.zoneIsComplete = false
            coordinator.voiceMemoriesEnabled = { true }
            coordinator.otherZonesHold = { key in
                guard !own.isMissing, let row = library.record(for: key) else { return false }
                // As ``OwnZoneScope``: a reply to the host's words is in no other zone.
                if key.type == .comment, let words = row.string("memoryID"),
                   library.record(for: SyncRecordKey(.memory, words))?.string("authorAccountID") == host { return false }
                return (row.string("ownerAccountID") ?? row.string("authorAccountID")) != host
            }
            coordinator.ownZoneUnreadInPass = { !own.isMissing && !own.isRead }
            coordinator.ownZone = .init(
                version: { key in
                    guard !own.isMissing, !own.lacks.contains(key.id), var row = library.record(for: key) else { return nil }
                    if key.type == .trip, row.string("updatedBy") == host { return nil }
                    if let trip = own.trips[key.id] { row.setReference("tripID", trip) }
                    return row
                }, completedReads: { own.reads }, knowsOnlyPart: { own.onlyPart })
            coordinator.ownZone?.isUnread = { own.unread.contains($0.id) }
            coordinator.ownZone?.missesUnknownRecords = { own.missesUnknown }
            coordinator.ownZone?.isMissing = { own.isMissing }
            coordinator.ownZone?.missingAnswers = { own.answers }
            coordinator.ownZone?.isKnown = { own.isKnown }
            writer = isPhone ? PhoneSyncWriter(guestZone: coordinator, ledger: { nil }, voiceMemoriesEnabled: { true }) : nil
            self.state = state
            driver = InMemorySyncDriver(coordinator: coordinator, server: server)
        }

        /// As the app: the own zone is read, then this zone, then it is passed
        /// over if something asks for it. Whether it was.
        @discardableResult
        func pass(isOwed: Bool = true, sends: Bool = true) -> Bool {
            if own.isMissing { own.answers += 1 } else if own.isRead { own.reads += 1 }
            driver.fetch()
            coordinator.settleDroppedAfterFetch { _ in false }
            if driver.server.isReachable { coordinator.zoneIsComplete = true }
            let all: [SyncRecord] = library.records.values.sorted { $0.key < $1.key }
            let asks: Bool = writer?.hasPhotoToTakeBack() == true
            if let writer {
                if asks || isOwed { writer.settleWholeZone(localRecords: all) }
            } else {
                let seen = view.visible(all), trips = Set(seen.filter { $0.type == .trip }.map(\.id))
                let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: seen, voiceMemoriesEnabled: true)
                coordinator.releaseHolds(outside: keys)
                coordinator.reconcileSharedSnapshot(seen, keys: keys, memoryChanges: nil)
            }
            if sends { driver.send(now: F.at(500)) }
            return asks
        }
    }

    private var folders: [URL] = []

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        super.tearDown()
    }

    private func folder() -> URL {
        folders.append(F.temporaryFolder())
        return folders[folders.count - 1]
    }

    private func by(_ account: String, _ record: SyncRecord) -> SyncRecord {
        var copy = record
        for field in ["ownerAccountID", "authorAccountID", "accountID", "updatedBy", "editorAccountID"] where record.type.spec.field(field) != nil {
            copy.set(field, account)
        }
        return copy
    }

    private func put(_ record: SyncRecord, by account: String, on server: InMemorySyncServer) {
        _ = server.save(by(account, record), recordName: SyncRecordName.make(type: record.type, id: record.id), systemFields: nil)
    }

    private func media(_ id: String, trip: String, day: String, place: String? = nil) -> SyncRecord {
        var photo = F.media(id, trip: trip, place: place)
        photo.set("localDayKey", day)
        return photo
    }

    private func note(_ id: String, day: String) -> SyncRecord {
        SyncRecord(type: .collectionMemory, id: id, fields: [
            "scopeRaw": .string("day"), "scopeKey": .string(day), "text": .string("that day"),
            "authorAccountID": .string(SyncAccountMap.localAlias), "createdAt": .date(F.at(1)), "updatedAt": .date(F.at(1))])
    }

    private func voice(_ id: String, media: String) -> SyncRecord {
        SyncRecord(type: .voiceMemory, id: id, fields: [
            "mediaID": .reference(media), "authorAccountID": .string(SyncAccountMap.localAlias),
            "createdAt": .date(F.at(1)), "updatedAt": .date(F.at(1))])
    }

    private struct Scene { let library: InMemorySyncLocalStore, server: InMemorySyncServer, own: OwnZone, folder: URL, phone: Device }

    /// The host's chapter with a photo of theirs, and one of the guest's in it
    /// on which both wrote.
    private func scene(isPhone: Bool = true, own: OwnZone = OwnZone()) throws -> Scene {
        let library = InMemorySyncLocalStore(), server = InMemorySyncServer(), folder = folder()
        put(F.trip("chapter"), by: host, on: server)
        put(media("theirs", trip: "chapter", day: "2026-01-01"), by: host, on: server)
        library.write(F.trip("private"))
        let phone = try Device(library, server, folder, own, me: me, host: host, isPhone: isPhone)
        for _ in 0..<2 { phone.pass() }
        for record in [
            by(SyncAccountMap.localAlias, F.place("spot", name: "our place")), media("mine", trip: "chapter", day: "2026-02-02", place: "spot"),
            F.memory("words", media: "mine", text: "mine", at: 1), F.favorite(media: "mine", on: true, at: 1), voice("voice", media: "mine"),
            F.memory("on-theirs", media: "theirs", text: "nice", at: 1), note("day", day: "2026-02-02"), note("both", day: "2026-01-01")
        ] { library.write(record) }
        for _ in 0..<3 { phone.pass() }
        put(F.memory("host-words", media: "mine", text: "theirs", at: 2), by: host, on: server)
        put(F.comment("host-reply", memory: "words", parent: nil, text: "theirs", at: 2), by: host, on: server)
        put(by(host, F.tag("host-tag", name: "theirs")), by: host, on: server)
        put(by(host, F.mediaTag(media: "mine", tag: "host-tag")), by: host, on: server)
        phone.pass()
        library.write(F.comment("reply", memory: "host-words", parent: nil, text: "mine", at: 3))
        for _ in 0..<3 { phone.pass() }
        XCTAssertTrue(held(server).isSuperset(of: [
            "MediaItem/mine", "Memory/words", "Memory/on-theirs", "Comment/reply", "CollectionMemory/day", "CollectionMemory/both", "VoiceMemory/voice"
        ]), "\(held(server).sorted())")
        return Scene(library: library, server: server, own: own, folder: folder, phone: phone)
    }

    private func held(_ server: InMemorySyncServer) -> Set<String> {
        Set(SyncRecordType.allCases.flatMap { (type: SyncRecordType) -> [String] in
            server.records(of: type).map { (record: SyncRecord) -> String in "\(type.rawValue)/\(record.id)" }
        })
    }

    private func move(_ library: InMemorySyncLocalStore, to trip: String?) {
        guard var row = library.record(for: photo) else { return XCTFail("The photo is not here") }
        row.setReference("tripID", trip)
        row.set("updatedAt", F.at(100))
        library.write(row)
    }

    private func isThere(_ scene: Scene) -> Bool { held(scene.server).contains("MediaItem/mine") }

    // MARK: What goes

    /// Into a chapter of one's own or into none: the photo goes with all of
    /// one's own that hangs off it, and nothing goes from this library.
    func testAPhotoMadePrivateLeavesTheHostsZone() throws {
        for trip in ["private", nil] {
            let scene = try scene()
            let before = held(scene.server)
            move(scene.library, to: trip)
            let here = Set(scene.library.records.keys)
            scene.phone.pass()
            XCTAssertTrue(isThere(scene), "The own zone was not read twice yet")
            XCTAssertTrue(scene.phone.writer?.awaitsOwnZone == true)
            var passes = 0
            for _ in 0..<6 where scene.phone.pass(isOwed: false) { passes += 1 }
            XCTAssertEqual(passes, 1, "No pass over and over")
            XCTAssertFalse(scene.phone.writer?.awaitsOwnZone == true)
            let gone = before.subtracting(held(scene.server))
            XCTAssertTrue(gone.isSuperset(of: ["MediaItem/mine", "Memory/words", "VoiceMemory/voice", "Comment/reply", "CollectionMemory/day"]))
            XCTAssertTrue(gone.contains { $0.hasPrefix("Favorite/") })
            XCTAssertTrue(held(scene.server).isSuperset(of: [
                "Trip/chapter", "MediaItem/theirs", "Memory/on-theirs", "CollectionMemory/both", "Memory/host-words", "Comment/host-reply",
                "Tag/host-tag", "Place/spot"
            ]), "\(gone.sorted())")
            XCTAssertEqual(Set(scene.library.records.keys), here)
            XCTAssertTrue(scene.phone.coordinator.pending.isEmpty)
        }
    }

    /// The phone takes out exactly what a Mac of the same guest does.
    func testAPhoneTakesOutWhatAMacDoes() throws {
        let left: [Set<String>] = try [true, false].map { isPhone in
            let scene = try scene(isPhone: isPhone)
            move(scene.library, to: "private")
            for _ in 0..<6 { scene.phone.pass() }
            return held(scene.server)
        }
        XCTAssertEqual(left[0], left[1])
        XCTAssertFalse(left[0].contains("MediaItem/mine"))
    }

    /// The host stopped sharing the chapter. The guest's photo in it goes.
    func testAPhotoWhoseChapterTheHostTookBackGoes() throws {
        let scene = try scene()
        scene.server.delete(.trip, recordName: SyncRecordName.make(type: .trip, id: "chapter"))
        for _ in 0..<6 { scene.phone.pass() }
        XCTAssertFalse(isThere(scene))
        XCTAssertNotNil(scene.library.record(for: photo))
    }

    /// Recently Deleted hides a photo for the host; only made private too it goes.
    func testRecentlyDeletedAloneLeavesThePhotoInTheZone() throws {
        let scene = try scene()
        guard var row = scene.library.record(for: photo) else { return XCTFail("Not here") }
        row.set("deletedAt", F.at(90))
        row.set("updatedAt", F.at(90))
        scene.library.write(row)
        for _ in 0..<6 { scene.phone.pass() }
        let there = scene.server.records(of: .mediaItem).first { $0.id == "mine" }
        XCTAssertNotNil(there?.fields["deletedAt"])
        move(scene.library, to: "private")
        for _ in 0..<6 { scene.phone.pass() }
        XCTAssertFalse(isThere(scene))
    }

    /// A gap that was there before: a photo deleted for good, by hand or not,
    /// is only missing for this phone, so it stays, marked as deleted if it
    /// was. A Mac takes it out.
    func testAPhotoDeletedForGoodIsLeftToAMac() throws {
        for isPhone in [true, false] {
            let scene = try scene(isPhone: isPhone)
            let hanging: [SyncRecordKey] = [photo] + scene.library.records.values.filter { $0.string("mediaID") == photo.id }.map(\.key)
            for key in hanging { scene.library.remove(key) }
            scene.phone.writer?.saved([], deleted: Set(hanging))
            for _ in 0..<6 { scene.phone.pass() }
            XCTAssertEqual(isThere(scene), isPhone)
        }
    }

    // MARK: What does not go

    /// Whatever keeps the own zone from agreeing, the photo waits, and goes
    /// once the own zone does agree.
    func testNothingGoesUntilTheOwnZoneAgrees() throws {
        let doubts: [(String, (OwnZone) -> Void, (OwnZone) -> Void)] = [
            ("not read", { $0.isRead = false }, { $0.isRead = true }),
            ("read in part", { $0.onlyPart = true }, { $0.onlyPart = false }),
            ("this photo unread", { $0.unread = ["mine"] }, { $0.unread = [] }),
            ("unknown records", { $0.missesUnknown = true }, { $0.missesUnknown = false }),
            ("emptied", { $0.lacks = ["mine"] }, { $0.lacks = [] }),
            ("still in the chapter", { $0.trips = ["mine": "chapter"] }, { $0.trips = [:] }),
            ("in another place", { $0.trips = ["mine": "elsewhere"] }, { $0.trips = [:] })
        ]
        for (name, doubt, settle) in doubts {
            let scene = try scene(), before = held(scene.server)
            doubt(scene.own)
            move(scene.library, to: "private")
            for _ in 0..<6 { scene.phone.pass() }
            XCTAssertEqual(held(scene.server), before, name)
            XCTAssertTrue(scene.phone.writer?.awaitsOwnZone == true, name)
            settle(scene.own)
            for _ in 0..<4 { scene.phone.pass(isOwed: false) }
            XCTAssertFalse(isThere(scene), name)
        }
    }

    func testAMissingPhotoIsNoDeletion() throws {
        let scene = try scene(), before = held(scene.server)
        for key in scene.library.records.keys where key.type != .trip { scene.library.remove(key) }
        for _ in 0..<6 { scene.phone.pass() }
        XCTAssertEqual(held(scene.server), before)
    }

    /// Moved on another device to a chapter the host shared just now: this
    /// phone has not read of it, and somebody else's place it is not.
    func testAChapterTheZoneDoesNotShowYetIsNotPrivate() throws {
        let scene = try scene(), before = held(scene.server)
        move(scene.library, to: "new")
        for _ in 0..<6 { scene.phone.pass() }
        XCTAssertEqual(held(scene.server), before)
        put(F.trip("new"), by: host, on: scene.server)
        for _ in 0..<4 { scene.phone.pass() }
        XCTAssertEqual(scene.server.records(of: .mediaItem).first { $0.id == "mine" }?.string("tripID"), "new")
    }

    /// Both have the same file, and the zone has the host's.
    func testTheHostsPhotoOfTheSameFileStays() throws {
        let scene = try scene()
        scene.library.write(F.media("theirs", trip: "private"))
        for _ in 0..<6 { scene.phone.pass() }
        XCTAssertTrue(held(scene.server).isSuperset(of: ["MediaItem/theirs", "MediaItem/mine", "Memory/on-theirs"]))
    }

    /// The picture is not sent for a photo that is on its way out.
    func testNoPictureFollowsAPhotoThatIsPrivate() throws {
        let scene = try scene()
        var picture = SyncRecord(type: .previewAsset, id: "preview:mine")
        picture.setReference("mediaID", "mine")
        picture.fields["preview"] = .asset(SyncAssetRef(sha256: "x", byteCount: 5, pixelWidth: 0, pixelHeight: 0))
        let made = picture
        scene.phone.view.madePicture = { $0 == "mine" ? made : nil }
        scene.phone.coordinator.localRecordChanged(picture.key)
        move(scene.library, to: "private")
        for _ in 0..<2 {
            scene.phone.driver.send(now: F.at(400))
            scene.phone.coordinator.localRecordChanged(picture.key)
        }
        XCTAssertEqual(scene.server.records(of: .previewAsset), [])
        // One already there goes with the photo, or after it.
        for photoIsThere in [true, false] {
            put(picture, by: me, on: scene.server)
            for _ in 0..<5 { scene.phone.pass(isOwed: photoIsThere) }
            XCTAssertEqual(scene.server.records(of: .previewAsset), [], "\(photoIsThere)")
            XCTAssertFalse(isThere(scene))
        }
    }

    // MARK: In between

    /// Moved back while the removal waits, on this phone or on another device
    /// so that only the library shows it: nothing goes, and it is shared.
    func testAPhotoMovedBackStays() throws {
        let scene = try scene(), before = held(scene.server)
        move(scene.library, to: "private")
        for _ in 0..<3 { scene.phone.pass(sends: false) }
        XCTAssertEqual(scene.phone.coordinator.pending.pending(photo)?.operation, .delete)
        move(scene.library, to: "chapter")
        scene.phone.driver.send(now: F.at(500))
        XCTAssertTrue(isThere(scene), "Sent between two passes")
        XCTAssertTrue(scene.phone.pass(isOwed: false), "It asks for the pass that calls it off")
        for _ in 0..<2 { scene.phone.pass() }
        XCTAssertTrue(scene.phone.coordinator.pending.isEmpty)
        XCTAssertEqual(held(scene.server), before)
    }

    /// Gone and moved back: it is shared as new, with the words.
    func testAPhotoThatWentCanBeSharedAgain() throws {
        for answerIsLost in [false, true] {
            let scene = try scene()
            move(scene.library, to: "private")
            for _ in 0..<3 { scene.phone.pass(sends: false) }
            if answerIsLost {
                // The deletions reached iCloud, and nobody heard of it.
                for key in scene.phone.coordinator.authorizedZoneRemovals {
                    guard let name = scene.phone.state.baseRecordName(for: key) else { continue }
                    scene.server.delete(key.type, recordName: name)
                }
            }
            for _ in 0..<3 { scene.phone.pass() }
            XCTAssertFalse(isThere(scene))
            move(scene.library, to: "chapter")
            for _ in 0..<3 { scene.phone.pass() }
            XCTAssertTrue(held(scene.server).isSuperset(of: ["MediaItem/mine", "Memory/words"]), "\(answerIsLost)")
        }
    }

    /// iCloud took the deletions and the answer was lost, then a fetch tells of
    /// them. What was written stays here, a reply to the host's words too,
    /// which no other zone has. Closed or not in between; moved back or not
    /// before the fetch, and with or without an own zone.
    func testNothingIsLostWithTheAnswer() throws {
        for run in 0..<8 {
            let isAlone = run & 1 != 0, isClosed = run & 2 != 0, isMovedBack = run & 4 != 0
            let scene = try scene(own: isAlone ? noOwnZone() : OwnZone()), before = Set(scene.library.records.keys)
            move(scene.library, to: "private")
            for _ in 0..<3 { scene.phone.pass(sends: false) }
            for read in scene.phone.coordinator.unresolvedExitReads() {
                let there = scene.server.read(read.recordName)
                scene.phone.coordinator.verifiedExit(read, record: there?.record, systemFields: there?.fields)
            }
            // The answer about the note comes, or the photo would not go.
            var gone = Set<String>()
            for _ in 0..<2 {
                for case .delete(let type, let name, let change) in scene.phone.coordinator.outgoingBatch(now: F.at(500)) {
                    scene.server.delete(type, recordName: name)
                    gone.insert(change.key.id)
                    if change.key.id == "day" { scene.phone.coordinator.didDelete(change) }
                }
            }
            XCTAssertTrue(gone.isSuperset(of: ["mine", "words", "reply"]), "\(run): \(gone)")
            try scene.phone.coordinator.flush(force: true)
            var phone = scene.phone
            if isClosed { phone = try Device(scene.library, scene.server, scene.folder, scene.own, me: me, host: host) }
            if isMovedBack {
                move(scene.library, to: "chapter")
                phone.coordinator.zoneIsComplete = true
                phone.writer?.settleWholeZone(localRecords: scene.library.records.values.sorted { $0.key < $1.key })
            }
            for _ in 0..<5 { phone.pass() }
            XCTAssertEqual(Set(scene.library.records.keys), before, "\(run)")
            XCTAssertTrue(phone.coordinator.heldBackKeys.isEmpty, "\(run)")
            XCTAssertTrue(phone.coordinator.pending.isEmpty, "\(run)")
            let there = held(scene.server), mine: Set<String> = ["MediaItem/mine", "Memory/words", "Comment/reply"]
            XCTAssertTrue(isMovedBack ? there.isSuperset(of: mine) : there.isDisjoint(with: mine), "\(run): \(there.sorted())")
        }
    }

    /// A day note goes with the photo and its earlier version follows, also
    /// when the note, the only one in the zone, went alone at first.
    func testAnEarlierVersionFollowsItsNote() throws {
        for isClosed in [false, true] {
            let scene = try scene()
            for id in ["both", "day"] {
                scene.library.remove(SyncRecordKey(.collectionMemory, id))
                scene.phone.writer?.saved([], deleted: [SyncRecordKey(.collectionMemory, id)])
            }
            scene.library.write(note("only", day: "2026-02-02"))
            scene.library.write(SyncRecord(type: .memoryRevision, id: "earlier", fields: [
                "memoryID": .reference("only"), "text": .string("before"), "editedBy": .string(SyncAccountMap.localAlias), "editedAt": .date(F.at(1))]))
            for _ in 0..<3 { scene.phone.pass() }
            let both: Set<String> = ["CollectionMemory/only", "MemoryRevision/earlier"]
            XCTAssertTrue(held(scene.server).isSuperset(of: both), "\(held(scene.server).sorted())")
            XCTAssertFalse(held(scene.server).contains("CollectionMemory/both"))
            move(scene.library, to: "private")
            for _ in 0..<3 { scene.phone.pass(sends: false) }
            for read in scene.phone.coordinator.unresolvedExitReads() {
                let there = scene.server.read(read.recordName)
                scene.phone.coordinator.verifiedExit(read, record: there?.record, systemFields: there?.fields)
            }
            for case .delete(let type, let name, let change) in scene.phone.coordinator.outgoingBatch(now: F.at(500)) where change.key.id == "only" {
                scene.server.delete(type, recordName: name)
                scene.phone.coordinator.didDelete(change)
            }
            XCTAssertEqual(held(scene.server).intersection(both), ["MemoryRevision/earlier"])
            try scene.phone.coordinator.flush(force: true)
            let phone = isClosed ? try Device(scene.library, scene.server, scene.folder, scene.own, me: me, host: host) : scene.phone
            for _ in 0..<5 { phone.pass() }
            XCTAssertTrue(held(scene.server).isDisjoint(with: both), "\(isClosed)")
            XCTAssertTrue(phone.coordinator.pending.isEmpty)
            XCTAssertNotNil(scene.library.record(for: SyncRecordKey(.memoryRevision, "earlier")))
        }
    }

    /// A note that only the photo kept there is edited while it is on its way
    /// out. The photo goes last; should the host's side drop it first, the edit
    /// stays here all the same. Closed or not in between.
    func testAnEditOfANoteOnItsWayOutStaysHere() throws {
        for run in 0..<4 {
            let isClosed = run & 1 != 0, isDroppedByTheHost = run & 2 != 0
            let scene = try scene()
            var place = placeNote("there"), name = placeName("there")
            scene.library.write(place)
            scene.library.write(name)
            for _ in 0..<3 { scene.phone.pass() }
            let notes: Set<String> = ["CollectionMemory/day", "PlaceNote/place", "PlaceOverride/name"]
            XCTAssertTrue(held(scene.server).isSuperset(of: notes), "\(held(scene.server).sorted())")
            move(scene.library, to: "private")
            for _ in 0..<3 { scene.phone.pass(sends: false) }
            for read in scene.phone.coordinator.unresolvedExitReads() {
                let there = scene.server.read(read.recordName)
                scene.phone.coordinator.verifiedExit(read, record: there?.record, systemFields: there?.fields)
            }
            for case .delete(let type, let recordName, let change) in scene.phone.coordinator.outgoingBatch(now: F.at(500)) {
                XCTAssertNotEqual(type, .mediaItem, "Before its notes")
                if notes.contains("\(type.rawValue)/\(change.key.id)") { continue }
                scene.server.delete(type, recordName: recordName)
                scene.phone.coordinator.didDelete(change)
            }
            if isDroppedByTheHost {
                scene.server.delete(.mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: "mine"))
                scene.phone.driver.fetch()
            }
            try scene.phone.coordinator.flush(force: true)
            let phone = isClosed ? try Device(scene.library, scene.server, scene.folder, scene.own, me: me, host: host) : scene.phone
            var day = note("day", day: "2026-02-02")
            for (field, value) in [("text", "secret")] { day.set(field, value); place.set(field, value) }
            name.set("nameOverride", "secret")
            for var row in [day, place, name] {
                row.set("updatedAt", F.at(200))
                scene.library.write(row)
                phone.writer?.saved([row.key], deleted: [])
            }
            for _ in 0..<6 {
                phone.pass()
                let there: [SyncRecord] = [SyncRecordType.collectionMemory, .placeNote, .placeOverride].flatMap { scene.server.records(of: $0) }
                XCTAssertFalse(there.contains { $0.string("text") == "secret" || $0.string("nameOverride") == "secret" }, "\(run)")
            }
            XCTAssertTrue(held(scene.server).isDisjoint(with: notes.union(["MediaItem/mine"])), "\(run): \(held(scene.server).sorted())")
            XCTAssertEqual(scene.library.record(for: day.key)?.string("text"), "secret", "\(run)")
            XCTAssertTrue(phone.coordinator.pending.isEmpty, "\(run)")
            // Shared again, the edit goes up.
            move(scene.library, to: "chapter")
            for _ in 0..<4 { phone.pass() }
            XCTAssertEqual(scene.server.records(of: .collectionMemory).first { $0.id == "day" }?.string("text"), "secret", "\(run)")
            XCTAssertEqual(scene.server.records(of: .placeNote).first?.string("text"), "secret", "\(run)")
            XCTAssertEqual(scene.server.records(of: .placeOverride).first?.string("nameOverride"), "secret", "\(run)")
        }
    }

    private func placeNote(_ text: String, source: String? = nil, at seconds: Double = 1) -> SyncRecord {
        var note = SyncRecord(type: .placeNote, id: "place", fields: [
            "placeKey": .string(SharingScopeResolver.placeNoteKey("our place")), "placeName": .string("our place"), "text": .string(text),
            "authorAccountID": .string(SyncAccountMap.localAlias), "updatedAt": .date(F.at(seconds))])
        if let source { note.setReference("sourceNoteID", source) }
        return note
    }

    private func placeName(_ text: String, at seconds: Double = 1) -> SyncRecord {
        SyncRecord(type: .placeOverride, id: "name", fields: [
            "placeID": .reference("spot"), "accountID": .string(SyncAccountMap.localAlias), "nameOverride": .string(text),
            "updatedAt": .date(F.at(seconds)), "updatedBy": .string(SyncAccountMap.localAlias)])
    }

    /// A place note taken from the note on another photo leaves with the last
    /// photo of the place in the zone, whether that other one was ever there.
    func testAPlaceNoteFromAnotherPhotoGoesToo() throws {
        for wasShared in [false, true] {
            let scene = try scene()
            var other = media("other", trip: wasShared ? "chapter" : "private", day: "2026-03-03", place: "spot")
            other = by(SyncAccountMap.localAlias, other)
            scene.library.write(other)
            scene.library.write(SyncRecord(type: .photoNote, id: "source", fields: [
                "mediaID": .reference("other"), "authorAccountID": .string(SyncAccountMap.localAlias), "text": .string("there"),
                "createdAt": .date(F.at(1)), "updatedAt": .date(F.at(1))]))
            scene.library.write(placeNote("there", source: "source"))
            scene.library.write(SyncRecord(type: .memoryRevision, id: "earlier", fields: [
                "memoryID": .reference("place"), "text": .string("before"), "editedBy": .string(SyncAccountMap.localAlias), "editedAt": .date(F.at(1))]))
            for _ in 0..<4 { scene.phone.pass() }
            let both: Set<String> = ["PlaceNote/place", "MemoryRevision/earlier"]
            XCTAssertEqual(held(scene.server).contains("MediaItem/other"), wasShared)
            if wasShared {
                other.setReference("tripID", "private")
                other.set("updatedAt", F.at(50))
                scene.library.write(other)
                for _ in 0..<5 { scene.phone.pass() }
                XCTAssertFalse(held(scene.server).contains("MediaItem/other"))
            }
            XCTAssertTrue(held(scene.server).isSuperset(of: both), "\(wasShared): \(held(scene.server).sorted())")
            move(scene.library, to: "private")
            for _ in 0..<5 { scene.phone.pass() }
            XCTAssertTrue(held(scene.server).isDisjoint(with: both.union(["MediaItem/mine"])), "\(wasShared): \(held(scene.server).sorted())")
        }
    }

    /// The place is still in the zone from a photo taken back. Another photo
    /// of it is shared and made private again before it could go: what is
    /// written about the place meanwhile stays here, and goes with a photo.
    func testAPlaceNoteWaitsForItsPhoto() throws {
        for isMadePrivateFirst in [false, true] {
            let scene = try scene()
            move(scene.library, to: "private")
            for _ in 0..<5 { scene.phone.pass() }
            XCTAssertFalse(isThere(scene))
            XCTAssertTrue(held(scene.server).contains("Place/spot"))
            scene.own.isRead = false
            move(scene.library, to: "chapter")
            scene.phone.pass()
            XCTAssertEqual(scene.phone.coordinator.pending.pending(photo)?.operation, .save)
            func write() {
                let earlier = SyncRecord(type: .memoryRevision, id: "earlier", fields: [
                    "memoryID": .reference("place"), "text": .string("before"), "editedBy": .string(SyncAccountMap.localAlias), "editedAt": .date(F.at(1))])
                for row in [placeNote("secret", at: 200), placeName("secret", at: 200), note("day", day: "2026-02-02"), earlier] {
                    scene.library.write(row)
                    scene.phone.writer?.saved([row.key], deleted: [])
                }
            }
            if !isMadePrivateFirst { write() }
            for _ in 0..<2 { scene.phone.pass() }
            move(scene.library, to: "private")
            if isMadePrivateFirst { write() }
            let notes: Set<String> = ["PlaceNote/place", "PlaceOverride/name", "CollectionMemory/day", "MediaItem/mine", "MemoryRevision/earlier"]
            for isRead in [false, false, true, true, true] {
                scene.own.isRead = isRead
                scene.phone.pass()
                XCTAssertTrue(held(scene.server).isDisjoint(with: notes), "\(isMadePrivateFirst): \(held(scene.server).sorted())")
            }
            XCTAssertTrue(scene.phone.coordinator.pending.isEmpty)
            move(scene.library, to: "chapter")
            for _ in 0..<4 { scene.phone.pass() }
            XCTAssertTrue(held(scene.server).isSuperset(of: notes), "\(isMadePrivateFirst): \(held(scene.server).sorted())")
        }
    }

    /// Agreed on earlier, but this pass could not read the own zone: a Mac may
    /// have moved the photo back since.
    func testAnAgreedRemovalWaitsForThePassToReadTheOwnZone() throws {
        let scene = try scene()
        move(scene.library, to: "private")
        for _ in 0..<3 { scene.phone.pass(sends: false) }
        scene.own.isRead = false
        for _ in 0..<2 { scene.phone.pass() }
        XCTAssertTrue(isThere(scene))
        scene.own.isRead = true
        scene.phone.pass()
        XCTAssertFalse(isThere(scene))
    }

    /// Words deleted by hand while their photo was on its way out stay deleted
    /// when it comes back.
    func testWordsDeletedByHandMeanwhileStayDeleted() throws {
        let scene = try scene(), words = SyncRecordKey(.memory, "words")
        move(scene.library, to: "private")
        for _ in 0..<3 { scene.phone.pass(sends: false) }
        scene.library.remove(words)
        scene.phone.writer?.saved([], deleted: [words])
        move(scene.library, to: "chapter")
        for _ in 0..<3 { scene.phone.pass() }
        XCTAssertTrue(isThere(scene))
        XCTAssertFalse(held(scene.server).contains("Memory/words"))
    }

    /// Closed after any number of removals went out, the app finishes the
    /// rest, not before it read the own zone again. Offline on the way.
    func testAnInterruptedRemovalIsFinished() throws {
        for count in 0..<7 {
            let scene = try scene()
            move(scene.library, to: "private")
            for _ in 0..<3 { scene.phone.pass(sends: false) }
            for read in scene.phone.coordinator.unresolvedExitReads() {
                let there = scene.server.read(read.recordName)
                scene.phone.coordinator.verifiedExit(read, record: there?.record, systemFields: there?.fields)
            }
            for case .delete(let type, let name, let change) in scene.phone.coordinator.outgoingBatch(now: F.at(500)).prefix(count) {
                scene.server.delete(type, recordName: name)
                scene.phone.coordinator.didDelete(change)
            }
            try scene.phone.coordinator.flush(force: true)
            let before = held(scene.server)
            let again = try Device(scene.library, scene.server, scene.folder, scene.own, me: me, host: host)
            again.driver.send(now: F.at(500))
            scene.server.isReachable = false
            again.pass()
            scene.server.isReachable = true
            again.pass()
            XCTAssertEqual(held(scene.server), before, "\(count): sent before the own zone agreed anew")
            for _ in 0..<4 { again.pass() }
            let rest = held(scene.server)
            XCTAssertTrue(rest.isDisjoint(with: ["MediaItem/mine", "Memory/words", "Comment/reply", "VoiceMemory/voice", "CollectionMemory/day"]), "\(count)")
            XCTAssertFalse(rest.contains { $0.hasPrefix("Favorite/") || $0.hasPrefix("MediaTag/") }, "\(count)")
            XCTAssertTrue(again.coordinator.pending.isEmpty, "\(count)")
        }
    }

    /// The Mac of the same guest is at it too, in either order.
    func testAMacOfTheSameGuestDoesTheSame() throws {
        for macFirst in [true, false] {
            let scene = try scene()
            let macLibrary = InMemorySyncLocalStore()
            for record in scene.library.records.values { macLibrary.write(record) }
            let mac = try Device(macLibrary, scene.server, folder(), OwnZone(), me: me, host: host, isPhone: false)
            for _ in 0..<2 { mac.pass() }
            for library in [scene.library, macLibrary] { move(library, to: "private") }
            for _ in 0..<6 { for device in macFirst ? [mac, scene.phone] : [scene.phone, mac] { device.pass() } }
            XCTAssertFalse(isThere(scene))
            let settled = scene.server.latestToken
            for _ in 0..<3 { for device in [mac, scene.phone] { device.pass() } }
            XCTAssertEqual(scene.server.latestToken, settled, "They keep sending")
            for library in [scene.library, macLibrary] {
                move(library, to: "chapter")
                XCTAssertNotNil(library.record(for: SyncRecordKey(.memory, "words")))
            }
            for _ in 0..<4 { for device in [scene.phone, mac] { device.pass() } }
            XCTAssertTrue(held(scene.server).isSuperset(of: ["MediaItem/mine", "Memory/words"]))
        }
    }

    // MARK: Without an own zone

    private func noOwnZone() -> OwnZone {
        let own = OwnZone()
        (own.isMissing, own.isKnown) = (true, false)
        return own
    }

    /// The guest has only an iPhone, and iCloud says that there is no own
    /// zone. The library here decides, in the second pass that hears so.
    func testWithoutAnOwnZoneTheLibraryDecides() throws {
        let scene = try scene(own: noOwnZone())
        move(scene.library, to: "private")
        scene.phone.pass()
        XCTAssertTrue(isThere(scene), "One answer is not enough")
        XCTAssertTrue(scene.phone.writer?.awaitsOwnZone == true)
        XCTAssertTrue(scene.phone.pass(isOwed: false))
        XCTAssertFalse(isThere(scene))
        XCTAssertFalse(held(scene.server).contains("Memory/words"))
    }

    /// No answer is not that answer.
    func testNoAnswerAboutTheOwnZoneMeansWait() throws {
        let scene = try scene(own: noOwnZone())
        scene.own.isMissing = false
        scene.own.isRead = false
        move(scene.library, to: "private")
        for _ in 0..<6 { scene.phone.pass() }
        XCTAssertTrue(isThere(scene))
    }

    /// A phone that ever knew an own zone, also before a restart, does not
    /// take its absence for leave.
    func testAnOwnZoneThatIsGoneSaysNothing() throws {
        let scene = try scene()
        (scene.own.isMissing, scene.own.isKnown) = (true, false)
        move(scene.library, to: "private")
        for _ in 0..<6 { scene.phone.pass() }
        XCTAssertTrue(isThere(scene))
        try scene.phone.coordinator.flush(force: true)
        let again = try Device(scene.library, scene.server, scene.folder, scene.own, me: me, host: host)
        for _ in 0..<6 { again.pass() }
        XCTAssertTrue(isThere(scene))
    }

    /// One appears, made by a new Mac: from then on it has to agree.
    func testAnOwnZoneThatAppearsDecidesAtOnce() throws {
        let scene = try scene(own: noOwnZone())
        move(scene.library, to: "private")
        for _ in 0..<3 { scene.phone.pass(sends: false) }
        (scene.own.isMissing, scene.own.isKnown) = (false, true)
        scene.own.trips = ["mine": "chapter"]
        for _ in 0..<6 { scene.phone.pass() }
        XCTAssertTrue(isThere(scene))
        scene.own.trips = [:]
        for _ in 0..<4 { scene.phone.pass() }
        XCTAssertFalse(isThere(scene))
    }

    /// Not while the library is being restored.
    func testNothingGoesDuringARestore() throws {
        for own in [OwnZone(), noOwnZone()] {
            let scene = try scene(own: own), before = held(scene.server)
            move(scene.library, to: "private")
            try scene.phone.coordinator.flush(force: true)
            // A mark that cannot be read counts as catching up.
            try Data("?".utf8).write(to: scene.folder.appendingPathComponent("restored-from-backup.json"))
            let again = try Device(scene.library, scene.server, scene.folder, own, me: me, host: host)
            XCTAssertTrue(again.state.isCatchingUpAfterRestore)
            for _ in 0..<6 { again.pass() }
            XCTAssertEqual(held(scene.server), before)
        }
    }

    /// The board counts one answer a pass, and starts over once the zone is there.
    func testTheBoardCountsPassesWithoutAnOwnZone() throws {
        let board = PlaceBoard(), folders = (folder(), folder())
        let accounts = SyncAccountMap(currentAccountID: me, partnerAccountID: host), library = InMemorySyncLocalStore()
        let zone = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: folders.0), database: .sharedDatabase, local: library)
        let own = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: folders.1), database: .privateDatabase, space: .own, local: library)
        board.attach(own)
        board.attach(zone, guests: true)
        func seen() -> [Int] { [zone.ownZone?.missingAnswers() ?? -1, zone.ownZone?.isKnown() == true ? 1 : 0] }
        board.noteOwnZoneMissing()
        XCTAssertEqual(seen(), [0, 0], "Between passes")
        for _ in 0..<2 {
            board.beginPass()
            for _ in 0..<3 { board.noteOwnZoneMissing() }
            board.endPass()
        }
        XCTAssertEqual(seen(), [2, 0])
        own.state.setBase(F.trip("private"), recordName: "trip", systemFields: nil)
        XCTAssertEqual(seen(), [0, 1])
        own.noteCompletedRead()
        XCTAssertEqual(seen(), [0, 1])
    }
}
