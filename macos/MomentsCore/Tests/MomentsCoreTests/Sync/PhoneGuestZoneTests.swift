import XCTest
@testable import MomentsCore

/// The owner's iPhone and one guest zone, in the order things go wrong in.
/// The random runs are in ``PhoneGuestZoneModelTests``.
final class PhoneGuestZoneTests: XCTestCase {
    private typealias F = SyncFixtures
    private let me = "acct-owner", guest = "acct-guest"

    private struct Phone {
        let coordinator: SyncCoordinator
        let writer: PhoneSyncWriter
        let driver: InMemorySyncDriver
        let own: OwnReads
    }

    /// Stands in for the own zone, which holds what the library does.
    private final class OwnReads { var count = 1 }

    /// Opened again on the same folder, it is the app after a restart.
    private func phone(_ library: InMemorySyncLocalStore, _ server: InMemorySyncServer, folder: URL, ledger: @escaping () -> GuestLedger) throws -> Phone {
        let state = try SyncStateStore(folder: folder)
        let view = GuestZoneView(library: library, side: .owner, currentAccountID: me, otherAccountID: guest)
        view.zoneVersion = { state.base(for: $0) }
        let coordinator = SyncCoordinator(
            accounts: SyncAccountMap(currentAccountID: me, partnerAccountID: guest), state: state, database: .privateDatabase, local: view)
        coordinator.readsBeforeRemoving = true
        coordinator.otherZonesHold = { library.record(for: $0) != nil }
        let own = OwnReads()
        coordinator.ownZone = .init(
            version: { library.record(for: $0) }, completedReads: { own.count }, knowsOnlyPart: { false })
        let writer = PhoneSyncWriter(guestZone: coordinator, ledger: { ledger() })
        return Phone(coordinator: coordinator, writer: writer, driver: InMemorySyncDriver(coordinator: coordinator, server: server), own: own)
    }

    private func pass(_ phone: Phone, _ library: InMemorySyncLocalStore, sends: Bool = true) {
        phone.own.count += 1
        phone.driver.fetch()
        phone.coordinator.settleDroppedAfterFetch { _ in false }
        phone.coordinator.zoneIsComplete = true
        phone.writer.settleWholeZone(localRecords: library.records.values.sorted { $0.key < $1.key })
        if sends { phone.driver.send(now: F.at(500)) }
    }

    private func named(_ record: SyncRecord) -> SyncRecord {
        var copy = record
        copy.set("updatedBy", SyncAccountMap.localAlias)
        return copy
    }

    private func library() -> InMemorySyncLocalStore {
        let library = InMemorySyncLocalStore()
        for record in [
            F.trip("shared"), F.trip("private"), named(F.place("spot", name: "our place")), F.media("photo", trip: "shared", place: "spot"),
            F.media("stays", trip: "shared"), F.memory("words", media: "photo", text: "mine", at: 1),
            F.comment("reply", memory: "words", parent: nil, text: "more", at: 2),
            named(F.tag("tag", name: "ours")), named(F.mediaTag(media: "photo", tag: "tag"))
        ] { library.write(record) }
        return library
    }

    private func held(_ server: InMemorySyncServer) -> Set<String> {
        Set(SyncRecordType.allCases.flatMap { (type: SyncRecordType) -> [String] in
            server.records(of: type).map { (record: SyncRecord) -> String in "\(type.rawValue)/\(record.id)" }
        })
    }

    private func ledger(_ trips: [String]) -> GuestLedger {
        var ledger = GuestLedger.joined(guest)
        ledger.scope.record(tripIDs: Set(trips), shared: true, at: F.at(0))
        return ledger
    }

    /// Pictures are made after the pass that sent their photos, and queued
    /// between passes. The iPhone sends them, never the library's own preview,
    /// and a later pass neither takes them out nor sends them again.
    func testOnlyAMadePictureGoesToTheGuest() throws {
        let folder = F.temporaryFolder(), server = InMemorySyncServer(), library = library()
        defer { try? FileManager.default.removeItem(at: folder) }
        func preview(_ hash: String) -> SyncRecord {
            var record = SyncRecord(type: .previewAsset, id: "preview:photo")
            record.setReference("mediaID", "photo")
            record.fields["preview"] = .asset(SyncAssetRef(sha256: hash, byteCount: 5, pixelWidth: 0, pixelHeight: 0))
            record.set("updatedAt", F.at(0))
            return record
        }
        library.write(preview("common"))
        let chosen = ledger(["shared"])
        let phone = try phone(library, server, folder: folder, ledger: { chosen })
        for _ in 0..<2 { pass(phone, library) }
        XCTAssertTrue(held(server).contains("MediaItem/photo"))
        XCTAssertEqual(server.records(of: .previewAsset), [], "The common one stays here")

        var made: SyncRecord? = preview("made")
        (phone.coordinator.local as? GuestZoneView)?.madePicture = { $0 == "photo" ? made : nil }
        let key = SyncRecordKey(.previewAsset, "preview:photo")
        phone.coordinator.localRecordChanged(key)
        XCTAssertTrue(phone.coordinator.isQueuedToSave(key))
        pass(phone, library)
        let sent = server.records(of: .previewAsset)
        XCTAssertEqual(sent.map { $0.fields["preview"] }, [made?.fields["preview"]])

        // The file goes once the zone has it.
        made = nil
        for _ in 0..<2 { pass(phone, library) }
        XCTAssertEqual(server.records(of: .previewAsset), sent)
        XCTAssertNil(phone.coordinator.pending.pending(key))
    }

    private let moved = SyncRecordKey(.mediaItem, "moved"), ahead = SyncRecordKey(.previewAsset, "preview:moved")

    private func picture(_ hash: String) -> SyncRecord {
        var record = SyncRecord(type: .previewAsset, id: ahead.id)
        record.setReference("mediaID", moved.id)
        record.fields["preview"] = .asset(SyncAssetRef(sha256: hash, byteCount: 5, pixelWidth: 0, pixelHeight: 0))
        record.set("updatedAt", F.at(0))
        return record
    }

    /// What the own zone says of the photo "moved"; of all else, the library.
    private final class Said { var trip: String?, isUnread = false, missesUnknown = false }

    /// A phone that is up to date gets this person's picture of "moved".
    private func pictureArrives(_ library: InMemorySyncLocalStore, _ server: InMemorySyncServer, folder: URL, said: Said, sentByMe: Bool = true) throws -> Phone {
        let chosen = ledger(["shared"]), moved = moved, ahead = ahead
        let phone = try phone(library, server, folder: folder, ledger: { chosen })
        phone.coordinator.ownZone = .init(
            version: { asked in asked == moved ? said.trip.map { F.media("moved", trip: $0) } : library.record(for: asked) },
            completedReads: { phone.own.count }, knowsOnlyPart: { false })
        phone.coordinator.ownZone?.isUnread = { $0 == moved && said.isUnread }
        phone.coordinator.ownZone?.missesUnknownRecords = { said.missesUnknown }
        (phone.coordinator.local as? GuestZoneView)?.isSentByMe = { $0 == ahead && sentByMe }
        for _ in 0..<4 { pass(phone, library) }
        _ = server.save(picture("x"), recordName: SyncRecordName.make(type: .previewAsset, id: ahead.id), systemFields: nil)
        return phone
    }

    /// As the app: a pass only when there is something to do. How many it took.
    private func reads(_ count: Int, _ phone: Phone, _ library: InMemorySyncLocalStore, notBefore: Int = 2) -> Int {
        var passed = 0
        for turn in 0..<count {
            phone.own.count += 1
            phone.driver.fetch()
            guard phone.writer.hasPictureToTakeOut() else { continue }
            XCTAssertGreaterThanOrEqual(turn, notBefore, "Not before two reads of the own zone")
            passed += 1
            pass(phone, library)
        }
        return passed
    }

    /// One's own picture is in the zone and its photo is not. Made private or
    /// deleted, the photo has no picture there either. One that is still to
    /// come, or was sent by the guest, keeps it, and so does one that is
    /// missing on this phone while the own zone has it or cannot say.
    func testThePictureOfAPhotoMadePrivateOrDeletedIsTakenOut() throws {
        func stays(here: Bool, own trip: String?, sentByMe: Bool = true, spoil: (Said) -> Void = { _ in }) throws -> Bool {
            let folder = F.temporaryFolder(), server = InMemorySyncServer(), library = library(), said = Said()
            defer { try? FileManager.default.removeItem(at: folder) }
            if here { library.write(F.media("moved", trip: "private")) }
            said.trip = trip
            spoil(said)
            let phone = try pictureArrives(library, server, folder: folder, said: said, sentByMe: sentByMe)
            let passed = reads(6, phone, library)
            let isThere: Bool = !server.records(of: .previewAsset).isEmpty
            XCTAssertEqual(passed, isThere ? 0 : 1, "No pass over and over")
            // Nor by a pass that runs for another reason.
            for _ in 0..<2 { pass(phone, library) }
            XCTAssertEqual(server.records(of: .previewAsset).isEmpty, !isThere)
            XCTAssertEqual(library.record(for: moved) != nil, here)
            XCTAssertTrue(held(server).isSuperset(of: ["MediaItem/photo", "MediaItem/stays", "Memory/words"]))
            return isThere
        }
        XCTAssertFalse(try stays(here: true, own: "private"))
        XCTAssertFalse(try stays(here: false, own: nil), "Deleted for good")
        XCTAssertTrue(try stays(here: true, own: "shared"), "The move is on its way")
        XCTAssertTrue(try stays(here: false, own: "private"), "Missing here is no deletion")
        for here in [true, false] {
            let trip: String? = here ? "private" : nil
            XCTAssertTrue(try stays(here: here, own: trip, sentByMe: false), "The guest's, of the same file")
            XCTAssertTrue(try stays(here: here, own: trip, spoil: { $0.isUnread = true }))
            XCTAssertTrue(try stays(here: here, own: trip, spoil: { $0.missesUnknown = true }))
        }
    }

    /// The own zone named the photo in every read, then it was emptied: those
    /// reads say nothing. Only two complete ones after that do.
    func testAnEmptiedOwnZoneIsReadAnewFirst() throws {
        let folder = F.temporaryFolder(), server = InMemorySyncServer(), library = library(), said = Said()
        defer { try? FileManager.default.removeItem(at: folder) }
        said.trip = "private"
        let phone = try pictureArrives(library, server, folder: folder, said: said)
        XCTAssertEqual(reads(4, phone, library), 0)
        said.trip = nil
        for _ in 0..<4 {
            XCTAssertFalse(phone.writer.hasPictureToTakeOut())
            phone.writer.settleWholeZone(localRecords: library.records.values.sorted { $0.key < $1.key })
            phone.driver.send(now: F.at(500))
        }
        XCTAssertEqual(server.records(of: .previewAsset).count, 1)
        // Looked at since it was emptied, so the second read is enough.
        XCTAssertEqual(reads(4, phone, library, notBefore: 1), 1)
        XCTAssertEqual(server.records(of: .previewAsset), [])
    }

    /// Both have the same file. The guest's photo is in the zone, so the
    /// picture stays, and no pass is asked for in vain.
    func testAPictureTheGuestsPhotoNeedsStays() throws {
        for here in [true, false] {
            let folder = F.temporaryFolder(), server = InMemorySyncServer(), library = library(), said = Said()
            defer { try? FileManager.default.removeItem(at: folder) }
            if here { library.write(F.media("moved", trip: "private")) }
            said.trip = here ? "private" : nil
            let phone = try pictureArrives(library, server, folder: folder, said: said)
            var theirs = F.media("moved", trip: "shared")
            theirs.set("ownerAccountID", guest)
            theirs.set("updatedBy", guest)
            _ = server.save(theirs, recordName: SyncRecordName.make(type: .mediaItem, id: "moved"), systemFields: nil)
            XCTAssertEqual(reads(6, phone, library), 0, "\(here)")
            for _ in 0..<3 { pass(phone, library) }
            XCTAssertEqual(server.records(of: .previewAsset).count, 1, "\(here)")
            XCTAssertTrue(held(server).contains("MediaItem/moved"))
        }
    }

    /// The own zone lacked the photo by mistake. Once it is there again and
    /// shared, photo and picture go out as new; also while the removal waits.
    func testAPhotoThatComesBackGetsItsPictureAgain() throws {
        for wasRemoved in [true, false] {
            let folder = F.temporaryFolder(), server = InMemorySyncServer(), library = library(), said = Said()
            defer { try? FileManager.default.removeItem(at: folder) }
            let phone = try pictureArrives(library, server, folder: folder, said: said)
            if wasRemoved {
                XCTAssertEqual(reads(4, phone, library), 1)
                XCTAssertEqual(server.records(of: .previewAsset), [])
            } else {
                for _ in 0..<3 { pass(phone, library, sends: false) }
                XCTAssertEqual(phone.coordinator.pending.pending(ahead)?.operation, .delete)
            }
            said.trip = "shared"
            library.write(F.media("moved", trip: "shared"))
            for _ in 0..<2 { pass(phone, library) }
            XCTAssertTrue(held(server).contains("MediaItem/moved"))
            XCTAssertEqual(server.records(of: .previewAsset).isEmpty, wasRemoved)
            guard wasRemoved else { continue }
            // The engine makes a picture for a photo that has none there.
            let made = picture("made")
            (phone.coordinator.local as? GuestZoneView)?.madePicture = { $0 == "moved" ? made : nil }
            phone.coordinator.localRecordChanged(ahead)
            for _ in 0..<2 { pass(phone, library) }
            XCTAssertEqual(server.records(of: .previewAsset).map { $0.fields["preview"] }, [made.fields["preview"]])
        }
    }

    /// The app is closed after any number of the removals: the rest still
    /// goes, also once nothing with the photo's name is left in the zone.
    func testARemovalThatWasInterruptedIsFinished() throws {
        let chosen = ledger(["shared"])
        var cut = 0, wasWhole = false
        while !wasWhole {
            let folder = F.temporaryFolder(), server = InMemorySyncServer(), library = library()
            defer { try? FileManager.default.removeItem(at: folder) }
            let first = try phone(library, server, folder: folder, ledger: { chosen })
            for _ in 0..<2 { pass(first, library) }
            XCTAssertTrue(held(server).isSuperset(of: ["Place/spot", "Tag/tag", "Memory/words", "Comment/reply", "MediaItem/photo"]))

            var photo = try XCTUnwrap(library.record(for: SyncRecordKey(.mediaItem, "photo")))
            photo.setReference("tripID", "private")
            photo.set("updatedAt", F.at(100))
            library.write(photo)
            first.writer.saved([photo.key], deleted: [])
            pass(first, library, sends: false)
            for read in first.coordinator.unresolvedExitReads() {
                let there = server.read(read.recordName)
                first.coordinator.verifiedExit(read, record: there?.record, systemFields: there?.fields)
            }
            first.coordinator.librarySaved()
            var done = 0
            for outgoing in first.coordinator.outgoingBatch(now: F.at(200)) {
                guard done < cut, case .delete(let type, let name, let change) = outgoing else { continue }
                XCTAssertTrue(server.delete(type, recordName: name))
                first.coordinator.didDelete(change)
                done += 1
            }
            wasWhole = done < cut
            try first.coordinator.flush()

            let second = try phone(library, server, folder: folder, ledger: { chosen })
            for _ in 0..<2 { pass(second, library) }
            XCTAssertEqual(held(server), ["Trip/shared", "MediaItem/stays"], "after \(cut) removals")
            XCTAssertNotNil(library.record(for: SyncRecordKey(.memory, "words")))

            // Shared again, all of it comes back.
            photo.setReference("tripID", "shared")
            photo.set("updatedAt", F.at(300))
            library.write(photo)
            second.writer.saved([photo.key], deleted: [])
            for _ in 0..<2 { pass(second, library) }
            XCTAssertTrue(held(server).isSuperset(of: ["Place/spot", "Tag/tag", "Memory/words", "Comment/reply", "MediaItem/photo"]), "after \(cut) removals")
            cut += 1
        }
        XCTAssertGreaterThan(cut, 5)
    }

    /// iCloud took the chapter out and the answer never came. Shared again
    /// meanwhile, it stays out: the phone cannot tell whose removal it was.
    /// Nothing is lost here, and stopping and sharing once more brings it back.
    func testAfterALostAnswerAChapterStaysOutUntilItIsSharedOnceMore() throws {
        for restarts in [false, true] {
            let folder = F.temporaryFolder(), server = InMemorySyncServer(), library = library()
            defer { try? FileManager.default.removeItem(at: folder) }
            var chosen = ledger(["shared"])
            var phone = try phone(library, server, folder: folder, ledger: { chosen })
            for _ in 0..<2 { pass(phone, library) }
            let before = held(server)
            chosen.scope.record(tripID: "shared", shared: false, at: F.at(100))
            pass(phone, library, sends: false)
            for read in phone.coordinator.unresolvedExitReads() {
                let there = server.read(read.recordName)
                phone.coordinator.verifiedExit(read, record: there?.record, systemFields: there?.fields)
            }
            phone.coordinator.librarySaved()
            var lost = 0
            for outgoing in phone.coordinator.outgoingBatch(now: F.at(200)) {
                guard case .delete(let type, let name, _) = outgoing else { continue }
                XCTAssertTrue(server.delete(type, recordName: name))
                lost += 1
            }
            XCTAssertEqual(lost, before.count)
            chosen.scope.record(tripID: "shared", shared: true, at: F.at(300))
            if restarts {
                try phone.coordinator.flush()
                phone = try self.phone(library, server, folder: folder, ledger: { chosen })
            } else {
                phone.writer.settleWholeZone(localRecords: library.records.values.sorted { $0.key < $1.key })
            }
            for _ in 0..<4 { pass(phone, library) }
            XCTAssertEqual(held(server), [], "restarts: \(restarts)")
            XCTAssertNotNil(library.record(for: SyncRecordKey(.memory, "words")))
            chosen.scope.record(tripID: "shared", shared: false, at: F.at(600))
            pass(phone, library)
            chosen.scope.record(tripID: "shared", shared: true, at: F.at(700))
            for _ in 0..<2 { pass(phone, library) }
            XCTAssertEqual(held(server), before, "restarts: \(restarts)")
        }
    }

    /// The app is closed after a page of the Mac's removals was saved, before
    /// the fetch ended: the removals are not read again, and still count.
    func testRemovalsReadJustBeforeTheAppClosedCount() throws {
        let folder = F.temporaryFolder(), server = InMemorySyncServer(), library = library()
        defer { try? FileManager.default.removeItem(at: folder) }
        let chosen = ledger(["shared"])
        let first = try phone(library, server, folder: folder, ledger: { chosen })
        for _ in 0..<2 { pass(first, library) }
        try first.coordinator.flush()
        let names: [(SyncRecordType, String)] = SyncRecordType.allCases.flatMap { (type: SyncRecordType) -> [(SyncRecordType, String)] in
            server.records(of: type).map { (record: SyncRecord) -> (SyncRecordType, String) in (type, SyncRecordName.make(type: type, id: record.id)) }
        }
        XCTAssertGreaterThan(names.count, 5)
        for (type, name) in names {
            XCTAssertTrue(server.delete(type, recordName: name))
            first.coordinator.fetchedDeletion(type: type, recordName: name)
        }
        // The holds cannot be written: what the zone held must not be
        // forgotten on disk either, or nothing tells of the removals.
        let holds = folder.appending(path: "held-back.json")
        try? FileManager.default.removeItem(at: holds)
        try FileManager.default.createDirectory(at: holds.appending(path: "in the way"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try first.coordinator.flush())
        XCTAssertFalse(try SyncStateStore(folder: folder).allBaseKeys().isEmpty)
        try FileManager.default.removeItem(at: holds)
        try first.coordinator.flush()

        let second = try phone(library, server, folder: folder, ledger: { chosen })
        XCTAssertTrue(second.coordinator.outgoingBatch(now: F.at(500)).isEmpty)
        second.coordinator.zoneIsComplete = true
        for _ in 0..<3 {
            second.own.count += 1
            second.writer.settleWholeZone(localRecords: library.records.values.sorted { $0.key < $1.key })
            second.driver.send(now: F.at(600))
        }
        XCTAssertEqual(held(server), [])
        XCTAssertNotNil(library.record(for: SyncRecordKey(.memory, "words")))
    }

    /// iCloud is full: the owner's Mac stopped the chapter, its removals went
    /// through and its ledger waits. However often this phone reads the old
    /// ledger, it does not put back what the Mac took out, nor an edit made
    /// here meanwhile. Shared again after that, it does.
    func testAnOldLedgerPutsNothingBack() throws {
        let folder = F.temporaryFolder(), server = InMemorySyncServer(), library = library()
        defer { try? FileManager.default.removeItem(at: folder) }
        library.write(SyncRecord(type: .collectionMemory, id: "about", fields: [
            "scopeRaw": .string("trip"), "scopeKey": .string("shared"), "text": .string("our days"), "authorAccountID": .string(SyncAccountMap.localAlias),
            "createdAt": .date(F.at(3)), "updatedAt": .date(F.at(3)), "updatedBy": .string(SyncAccountMap.localAlias)
        ]))
        var chosen = ledger(["shared"])
        var phone = try phone(library, server, folder: folder, ledger: { chosen })
        for _ in 0..<2 { pass(phone, library) }
        XCTAssertTrue(held(server).contains("CollectionMemory/about"))
        for type in SyncRecordType.allCases {
            for record in server.records(of: type) { XCTAssertTrue(server.delete(type, recordName: SyncRecordName.make(type: type, id: record.id))) }
        }
        // One edit was queued before the phone heard of the removals.
        for (type, id) in [(SyncRecordType.mediaItem, "photo"), (.memory, "words"), (.trip, "shared")] {
            var edited = try XCTUnwrap(library.record(for: SyncRecordKey(type, id)))
            edited.set("updatedAt", F.at(550))
            library.write(edited)
            phone.writer.saved([edited.key], deleted: [])
        }
        phone.driver.send(now: F.at(560))
        XCTAssertEqual(held(server), [], "a refused save")
        for _ in 0..<5 { pass(phone, library) }
        XCTAssertEqual(held(server), [])
        try phone.coordinator.flush()
        phone = try self.phone(library, server, folder: folder, ledger: { chosen })
        for _ in 0..<5 { pass(phone, library) }
        XCTAssertEqual(held(server), [], "after a restart")
        chosen.scope.record(tripID: "shared", shared: false, at: F.at(600))
        pass(phone, library)
        XCTAssertEqual(held(server), [])
        chosen.scope.record(tripID: "shared", shared: true, at: F.at(700))
        for _ in 0..<2 { pass(phone, library) }
        XCTAssertTrue(held(server).isSuperset(of: ["Trip/shared", "MediaItem/photo", "Memory/words", "CollectionMemory/about"]))
    }
}
