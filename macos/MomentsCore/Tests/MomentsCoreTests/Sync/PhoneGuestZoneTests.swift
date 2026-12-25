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
    /// meanwhile, all of it goes back, though the phone has no Mac to do so.
    func testAChapterSharedAgainAfterALostAnswerComesBack() throws {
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
            XCTAssertEqual(held(server), before, "restarts: \(restarts)")
        }
    }

    /// This phone's removal never arrived and was taken back; a save settled
    /// that. What the Mac removes later is not this phone's to put back.
    func testAnAnsweredRemovalGivesNoRightToPutBack() throws {
        let folder = F.temporaryFolder(), server = InMemorySyncServer(), library = library()
        defer { try? FileManager.default.removeItem(at: folder) }
        var chosen = ledger(["shared"])
        let phone = try phone(library, server, folder: folder, ledger: { chosen })
        for _ in 0..<2 { pass(phone, library) }
        let before = held(server)
        chosen.scope.record(tripID: "shared", shared: false, at: F.at(100))
        pass(phone, library, sends: false)
        for read in phone.coordinator.unresolvedExitReads() {
            let there = server.read(read.recordName)
            phone.coordinator.verifiedExit(read, record: there?.record, systemFields: there?.fields)
        }
        phone.coordinator.librarySaved()
        XCTAssertEqual(phone.coordinator.outgoingBatch(now: F.at(200)).count, before.count, "sent, and lost on the way")
        chosen.scope.record(tripID: "shared", shared: true, at: F.at(300))
        for _ in 0..<2 { pass(phone, library) }
        XCTAssertEqual(held(server), before)
        for type in SyncRecordType.allCases {
            for record in server.records(of: type) { XCTAssertTrue(server.delete(type, recordName: SyncRecordName.make(type: type, id: record.id))) }
        }
        for _ in 0..<4 { pass(phone, library) }
        XCTAssertEqual(held(server), [])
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
