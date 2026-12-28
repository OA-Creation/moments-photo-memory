import Foundation
import XCTest
@testable import MomentsCore

/// Owner share: a first upload landed, its answer was lost and the app quit;
/// the record was then changed elsewhere, and the trip left the share before
/// that change was fetched. The change is merged into the library first, and
/// the zone's copy leaves only once the library is saved.
final class OwnerExitMergeTests: XCTestCase {
    private typealias F = SyncFixtures
    private let trip = F.trip("chosen")
    private let photo = F.media("photo", trip: "chosen")
    private let draft = F.memory("draft", media: "photo", text: "first")

    private var server: InMemorySyncServer!
    private var folders: [URL] = []

    override func setUp() { server = InMemorySyncServer() }

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
    }

    // MARK: Helpers

    private func open(_ rows: [SyncRecord], folder: URL? = nil) throws -> SimulatedDevice {
        let place = folder ?? F.temporaryFolder()
        if folder == nil { folders.append(place) }
        return try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                   database: .privateDatabase, records: rows, stateFolder: place)
    }

    private func rows(of device: SimulatedDevice) -> [SyncRecord] { Array(device.local.records.values) }

    private func resolve(_ device: SimulatedDevice, trips: Set<String>, snapshot: Bool) {
        let rows = rows(of: device)
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: rows)
        if snapshot {
            device.coordinator.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
        } else {
            device.coordinator.updateSharedKeys(keys)
            device.coordinator.reconcile(localRecords: rows)
        }
    }

    /// The first upload of `rows` lands, the answer is lost, and the app
    /// quits. Opened again with the same library.
    private func reopenAfterLostUpload(_ rows: [SyncRecord], trips: Set<String>, snapshot: Bool) throws -> SimulatedDevice {
        let first = try open(rows)
        resolve(first, trips: trips, snapshot: snapshot)
        try first.coordinator.flush(force: true)
        for case let .save(wire, name, fields, _) in first.coordinator.outgoingBatch() {
            guard case .saved? = server.save(wire, recordName: name, systemFields: fields)
            else { XCTFail("The server should store the first save"); continue }
        }
        try first.coordinator.flush(force: true)
        return try open(rows, folder: first.folder)
    }

    private func zoneCopy(_ key: SyncRecordKey) -> (row: SyncRecord, name: String, tag: Data)? {
        for case let .saved(row, name, tag) in server.changes(since: 0)?.changes ?? []
        where row.type == key.type && (row.id == key.id || row.string(SyncSchema.idField) == key.id) {
            return (row, name, tag)
        }
        return nil
    }

    private func inZone(_ key: SyncRecordKey) -> Bool { zoneCopy(key) != nil }

    /// Another device's save over the zone's copy.
    private func changeElsewhere(_ key: SyncRecordKey, _ change: (inout SyncRecord) -> Void) throws {
        var copy = try XCTUnwrap(zoneCopy(key))
        change(&copy.row)
        guard case .saved? = server.save(copy.row, recordName: copy.name, systemFields: copy.tag)
        else { return XCTFail("The server should store the change") }
    }

    private func setText(_ text: String, at seconds: Double) -> (inout SyncRecord) -> Void {
        { row in
            row["text"] = .string(text)
            row["updatedAt"] = .date(F.at(seconds))
        }
    }

    private func settle(_ device: SimulatedDevice, trips: Set<String> = [], snapshot: Bool) {
        for _ in 0..<2 {
            device.driver.sync()
            resolve(device, trips: trips, snapshot: snapshot)
        }
        device.driver.sync()
    }

    private func keptWords(_ device: SimulatedDevice) -> [String] {
        rows(of: device).filter { $0.type == .memoryRevision }.compactMap { $0.string("text") }.sorted()
    }

    private func deletes(_ device: SimulatedDevice) -> Set<SyncRecordKey> {
        Set(device.coordinator.pending.keys(for: .delete))
    }

    private func eachMode(_ body: (Bool) throws -> Void) rethrows {
        for snapshot in [false, true] {
            server = InMemorySyncServer()
            try body(snapshot)
        }
    }

    // MARK: Who changed it

    /// Not changed here since it was sent: the other version is taken whole,
    /// even where its change time is no later. The words sent are kept too,
    /// since the zone may never have stored them.
    func testOnlyChangedElsewhereIsTakenWhole() throws {
        for seconds in [0.0, 100] {
            try eachMode { snapshot in
                let device = try reopenAfterLostUpload([trip, photo, draft], trips: [trip.id], snapshot: snapshot)
                try changeElsewhere(trip.key) { $0["name"] = .string("Renamed by them"); $0["updatedAt"] = .date(F.at(seconds)) }
                try changeElsewhere(draft.key, setText("other Mac", at: seconds))
                resolve(device, trips: [], snapshot: snapshot)
                settle(device, snapshot: snapshot)
                XCTAssertEqual(device.local.record(for: trip.key)?.string("name"), "Renamed by them")
                XCTAssertEqual(device.text(of: draft.id), "other Mac")
                XCTAssertEqual(keptWords(device), ["first"])
                for row in [trip, photo, draft] { XCTAssertFalse(inZone(row.key), "\(row.key), snapshot \(snapshot)") }
                XCTAssertTrue(device.coordinator.pending.isEmpty)
                XCTAssertNil(device.coordinator.pending.exitedWrites)
            }
        }
    }

    /// Changed on both sides: the later change wins. Words that lose stay
    /// here as an earlier version and never go into the zone.
    func testChangedOnBothSidesTakesTheLaterAndKeepsTheOtherWords() throws {
        for (theirs, winner, loser) in [(100.0, "mine", "other Mac"), (300, "other Mac", "mine")] {
            try eachMode { snapshot in
                let device = try reopenAfterLostUpload([trip, photo, draft], trips: [trip.id], snapshot: snapshot)
                try changeElsewhere(draft.key, setText("other Mac", at: theirs))
                try changeElsewhere(trip.key) { $0["name"] = .string("other Mac"); $0["updatedAt"] = .date(F.at(theirs)) }
                device.edit(F.memory(draft.id, media: photo.id, text: "mine", at: 200))
                device.edit(F.trip(trip.id, name: "mine", at: 200))
                resolve(device, trips: [], snapshot: snapshot)
                settle(device, snapshot: snapshot)
                XCTAssertEqual(device.text(of: draft.id), winner)
                XCTAssertEqual(device.local.record(for: trip.key)?.string("name"), winner)
                XCTAssertEqual(keptWords(device), [loser])
                XCTAssertFalse(inZone(draft.key))
                XCTAssertFalse(inZone(trip.key))
                XCTAssertTrue(server.records(of: .memoryRevision).isEmpty)
            }
        }
    }

    /// Nor does the version changed elsewhere take a chapter off a line that
    /// names it here: the words here came from there.
    func testALineKeepsTheChaptersNamedHereWhenItLeaves() throws {
        let next = F.trip("next")
        var line = PhoneRuleFixtures.dayNote("line", day: "2023-11-14", trip: trip.id)
        line.setReference("sourceNoteID", SourceNotes.chapters([trip.id, next.id]))
        line["text"] = .string("first")
        for (theirs, editedHere) in [(100.0, false), (100, true), (300, true)] {
            try eachMode { snapshot in
                let rows = [trip, next, photo, F.media("other", trip: next.id), line]
                let device = try reopenAfterLostUpload(rows, trips: [trip.id, next.id], snapshot: snapshot)
                try changeElsewhere(line.key) {
                    self.setText("other Mac", at: theirs)(&$0)
                    $0.setReference("sourceNoteID", SourceNotes.chapters([self.trip.id]))
                }
                if editedHere {
                    var mine = line
                    setText("mine", at: 200)(&mine)
                    device.edit(mine)
                }
                resolve(device, trips: [], snapshot: snapshot)
                settle(device, snapshot: snapshot)
                XCTAssertFalse(inZone(line.key))
                let here = device.local.record(for: line.key)?.string("sourceNoteID")
                XCTAssertEqual(SourceNotes.trips(here), [trip.id, next.id], "changed there at \(theirs), here: \(editedHere), snapshot \(snapshot)")
            }
        }
    }

    /// The zone refused the first save, because his iPhone's words were there
    /// first. The words here were sent but never stored: they are not lost,
    /// whether the answer comes after the trip left or never.
    func testWordsTheZoneRefusedAreNeverLost() throws {
        for (seconds, winner, loser) in [(200.0, "mac", "phone"), (50, "phone", "mac")] {
            for quit in [false, true] {
                try eachMode { snapshot in
                    let rows = [trip, photo, F.memory(draft.id, media: photo.id, text: "mac", at: seconds)]
                    var device = try open(rows)
                    resolve(device, trips: [trip.id], snapshot: snapshot)
                    let wire = device.coordinator.accounts.toWire(F.memory(draft.id, media: photo.id, text: "phone", at: 100))
                    guard case .saved? = server.save(wire, recordName: SyncRecordName.make(type: .memory, id: draft.id), systemFields: nil)
                    else { return XCTFail("The server should store the phone's words") }
                    let batch = device.coordinator.outgoingBatch()
                    XCTAssertTrue(batch.contains { $0.change.key == draft.key })
                    try device.coordinator.flush(force: true)
                    if quit { device = try open(rows, folder: device.folder) }
                    resolve(device, trips: [], snapshot: snapshot)
                    for case let .save(row, name, fields, change) in batch where !quit {
                        switch server.save(row, recordName: name, systemFields: fields) {
                        case let .saved(stored, tag)?:
                            device.coordinator.didSave(change, serverRecord: stored, recordName: name, systemFields: tag)
                        case let .conflict(current, tag)?:
                            device.coordinator.saveConflicted(change, serverRecord: current, recordName: name, systemFields: tag)
                        default:
                            XCTFail("Unexpected answer")
                        }
                    }
                    settle(device, snapshot: snapshot)
                    let name = "at \(seconds), quit \(quit), snapshot \(snapshot)"
                    XCTAssertEqual(device.text(of: draft.id), winner, name)
                    XCTAssertEqual(keptWords(device), [loser], name)
                    XCTAssertFalse(inZone(draft.key), name)
                }
            }
        }
    }

    /// Taken out of a trip that stays shared, here only. Another change of
    /// the same record elsewhere, however late, does not move it back: the
    /// private words on it would go out with it.
    func testWhatWasMovedOutHereIsNotMovedBack() throws {
        let secret = F.trip("secret"), other = F.media("other", trip: "secret")
        for seconds in [100.0, 300] {
            try eachMode { snapshot in
                let name = "at \(seconds), snapshot \(snapshot)"
                let lost = try reopenAfterLostUpload([trip, secret, photo, other], trips: [trip.id], snapshot: snapshot)
                try changeElsewhere(photo.key) { $0["localDayKey"] = .string("2023-11-15"); $0["updatedAt"] = .date(F.at(seconds)) }
                var moved = photo
                moved["tripID"] = .reference(secret.id)
                moved["updatedAt"] = .date(F.at(200))
                let words = F.memory("words", media: photo.id, text: "private", at: 210)
                let device = try open([trip, secret, moved, other, words], folder: lost.folder)
                resolve(device, trips: [trip.id], snapshot: snapshot)
                settle(device, trips: [trip.id], snapshot: snapshot)
                XCTAssertEqual(device.local.record(for: photo.key)?.string("tripID"), secret.id, name)
                XCTAssertEqual(device.local.record(for: photo.key)?.string("localDayKey") == "2023-11-15", seconds > 200, name)
                XCTAssertFalse(inZone(photo.key), name)
                XCTAssertTrue(server.records(of: .memory).isEmpty, name)
            }
            try eachMode { snapshot in
                let name = "words at \(seconds), snapshot \(snapshot)"
                let rows = [trip, secret, photo, other]
                let lost = try reopenAfterLostUpload(rows + [draft], trips: [trip.id], snapshot: snapshot)
                try changeElsewhere(draft.key, setText("other Mac", at: seconds))
                let device = try open(rows + [F.memory(draft.id, media: other.id, text: "private", at: 200)], folder: lost.folder)
                resolve(device, trips: [trip.id], snapshot: snapshot)
                settle(device, trips: [trip.id], snapshot: snapshot)
                XCTAssertEqual(device.local.record(for: draft.key)?.string("mediaID"), other.id, name)
                XCTAssertFalse(inZone(draft.key), name)
                XCTAssertTrue(server.records(of: .memoryRevision).isEmpty, name)
            }
        }
    }

    /// Moved between two shared trips here and sent again, but the zone
    /// refused it because of a change elsewhere. Then only the new trip
    /// leaves the share: the photo stays in it and does not go back.
    func testWhatWasMovedToATripThatLeftIsNotMovedBack() throws {
        let next = F.trip("next")
        for seconds in [100.0, 300] {
            try eachMode { snapshot in
                let name = "at \(seconds), snapshot \(snapshot)"
                let both: Set<String> = [trip.id, next.id]
                let lost = try reopenAfterLostUpload([trip, next, photo], trips: both, snapshot: snapshot)
                try changeElsewhere(photo.key) { $0["localDayKey"] = .string("2023-11-15"); $0["updatedAt"] = .date(F.at(seconds)) }
                var moved = photo
                moved["tripID"] = .reference(next.id)
                moved["updatedAt"] = .date(F.at(200))
                let again = try open([trip, next, moved], folder: lost.folder)
                resolve(again, trips: both, snapshot: snapshot)
                XCTAssertTrue(again.coordinator.outgoingBatch().contains { $0.change.key == photo.key }, name)
                try again.coordinator.flush(force: true)
                let words = F.memory("words", media: photo.id, text: "private", at: 210)
                let device = try open([trip, next, moved, words], folder: lost.folder)
                resolve(device, trips: [trip.id], snapshot: snapshot)
                settle(device, trips: [trip.id], snapshot: snapshot)
                XCTAssertEqual(device.local.record(for: photo.key)?.string("tripID"), next.id, name)
                XCTAssertFalse(inZone(photo.key), name)
                XCTAssertTrue(server.records(of: .memory).isEmpty, name)
            }
        }
    }

    /// Deleted here: there is nothing to merge into, and the zone may hold
    /// the only copy of the other device's words.
    func testDeletedHereStaysInTheZone() throws {
        try eachMode { snapshot in
            let device = try reopenAfterLostUpload([trip, photo, draft], trips: [trip.id], snapshot: snapshot)
            try changeElsewhere(draft.key, setText("other Mac", at: 100))
            resolve(device, trips: [], snapshot: snapshot)
            device.delete(draft.key)
            settle(device, snapshot: snapshot)
            XCTAssertEqual(zoneCopy(draft.key)?.row.string("text"), "other Mac")
        }
    }

    /// Deleted here between the merge and the save of the library.
    func testDeletedHereBeforeTheMergeIsSavedStaysInTheZone() throws {
        try eachMode { snapshot in
            let device = try reopenAfterLostUpload([trip, photo, draft], trips: [trip.id], snapshot: snapshot)
            try changeElsewhere(draft.key, setText("other Mac", at: 100))
            resolve(device, trips: [], snapshot: snapshot)
            device.driver.fetch()
            device.local.remove(draft.key)
            device.coordinator.librarySaved()
            XCTAssertFalse(deletes(device).contains(draft.key))
        }
    }

    // MARK: Saved first, removed second

    /// The library could not be saved: nothing leaves, also after a restart
    /// that brings back the library from before the merge. Then it merges
    /// again, and leaves.
    func testNothingLeavesBeforeTheLibraryIsSaved() throws {
        for flushed in [false, true] {
            try eachMode { snapshot in
                let name = "flushed \(flushed), snapshot \(snapshot)"
                let device = try reopenAfterLostUpload([trip, photo, draft], trips: [trip.id], snapshot: snapshot)
                try changeElsewhere(draft.key, setText("other Mac", at: 100))
                resolve(device, trips: [], snapshot: snapshot)
                device.driver.fetch()
                resolve(device, trips: [], snapshot: snapshot)
                XCTAssertEqual(device.text(of: draft.id), "other Mac", name)
                XCTAssertFalse(deletes(device).contains(draft.key), name)
                XCTAssertFalse(device.coordinator.outgoingBatch().contains { $0.change.key == draft.key }, name)
                // The worst order: the sync state reached the disk, the library did not.
                if flushed { try device.coordinator.flush(force: true) }

                let again = try open([trip, photo, draft], folder: device.folder)
                resolve(again, trips: [], snapshot: snapshot)
                XCTAssertFalse(deletes(again).contains(draft.key), name)
                XCTAssertTrue(inZone(draft.key), name)
                settle(again, snapshot: snapshot)
                XCTAssertEqual(again.text(of: draft.id), "other Mac", name)
                XCTAssertFalse(inZone(draft.key), name)
            }
        }
    }

    /// The library refuses the merged row, or the words to keep.
    func testARefusedMergeKeepsTheZonesCopy() throws {
        for refused in [SyncRecordType.memory, .memoryRevision] {
            try eachMode { snapshot in
                let first = try reopenAfterLostUpload([trip, photo, draft], trips: [trip.id], snapshot: snapshot)
                try changeElsewhere(draft.key, setText("other Mac", at: 300))
                let store = RefusingStore([trip, photo, F.memory(draft.id, media: photo.id, text: "mine", at: 200)])
                store.refused = refused
                let sync = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
                                           state: try SyncStateStore(folder: first.folder), database: .privateDatabase, local: store)
                let driver = InMemorySyncDriver(coordinator: sync, server: server)
                sync.updateSharedKeys([])
                driver.sync()
                sync.updateSharedKeys([])
                driver.sync()
                XCTAssertTrue(inZone(draft.key), "\(refused)")
                XCTAssertEqual(store.record(for: draft.key)?.string("text"), "mine", "\(refused)")
                store.refused = nil
                sync.updateSharedKeys([])
                driver.sync()
                XCTAssertFalse(inZone(draft.key), "\(refused)")
                XCTAssertEqual(store.record(for: draft.key)?.string("text"), "other Mac", "\(refused)")
            }
        }
    }

    // MARK: Offline, restarts, reading again

    func testOfflineKeepsTheRemovalUntilItGoesThrough() throws {
        try eachMode { snapshot in
            let device = try reopenAfterLostUpload([trip, photo, draft], trips: [trip.id], snapshot: snapshot)
            try changeElsewhere(draft.key, setText("other Mac", at: 100))
            resolve(device, trips: [], snapshot: snapshot)
            server.isReachable = false
            settle(device, snapshot: snapshot)
            XCTAssertEqual(device.text(of: draft.id), "first")
            server.isReachable = true
            device.driver.fetch()
            server.isReachable = false
            settle(device, snapshot: snapshot)
            XCTAssertEqual(device.text(of: draft.id), "other Mac")
            XCTAssertTrue(deletes(device).contains(draft.key))
            server.isReachable = true
            XCTAssertTrue(inZone(draft.key))
            settle(device, snapshot: snapshot)
            XCTAssertFalse(inZone(draft.key))
            XCTAssertEqual(device.text(of: draft.id), "other Mac")
        }
    }

    /// Quit after the merge was saved, before the removal went out. Words
    /// written since stay private and are not merged a second time, however
    /// often the zone is read from the start.
    func testRestartAfterTheMergeNeverMergesTwice() throws {
        try eachMode { snapshot in
            let device = try reopenAfterLostUpload([trip, photo, draft], trips: [trip.id], snapshot: snapshot)
            try changeElsewhere(draft.key, setText("other Mac", at: 100))
            resolve(device, trips: [], snapshot: snapshot)
            device.driver.fetch()
            device.coordinator.librarySaved()
            XCTAssertTrue(deletes(device).contains(draft.key))
            device.edit(F.memory(draft.id, media: photo.id, text: "private", at: 200))
            try device.coordinator.flush(force: true)

            let again = try open(rows(of: device), folder: device.folder)
            for _ in 0..<2 {
                InMemorySyncDriver(coordinator: again.coordinator, server: server).fetch()
                resolve(again, trips: [], snapshot: snapshot)
            }
            again.driver.sync()
            XCTAssertFalse(inZone(draft.key))
            XCTAssertEqual(again.text(of: draft.id), "private")
            XCTAssertEqual(keptWords(again), ["first"], "Only what the one merge kept")
        }
    }

    /// A read started before the removal and finished after it.
    func testALateReadAfterTheRemovalChangesNothing() throws {
        try eachMode { snapshot in
            let device = try reopenAfterLostUpload([trip, photo, draft], trips: [trip.id], snapshot: snapshot)
            try changeElsewhere(draft.key, setText("other Mac", at: 100))
            let late = try XCTUnwrap(zoneCopy(draft.key))
            resolve(device, trips: [], snapshot: snapshot)
            settle(device, snapshot: snapshot)
            XCTAssertFalse(inZone(draft.key))
            device.edit(F.memory(draft.id, media: photo.id, text: "private", at: 200))
            device.coordinator.fetched(late.row, recordName: late.name, systemFields: late.tag)
            settle(device, snapshot: snapshot)
            XCTAssertEqual(device.text(of: draft.id), "private")
            XCTAssertFalse(inZone(draft.key))
            XCTAssertTrue(device.coordinator.pending.isEmpty)
        }
    }

    /// Changed elsewhere once more while the removal waits.
    func testAnotherChangeWhileTheRemovalWaitsIsMergedToo() throws {
        try eachMode { snapshot in
            let device = try reopenAfterLostUpload([trip, photo, draft], trips: [trip.id], snapshot: snapshot)
            try changeElsewhere(draft.key, setText("other Mac", at: 100))
            resolve(device, trips: [], snapshot: snapshot)
            device.driver.fetch()
            device.coordinator.librarySaved()
            XCTAssertTrue(deletes(device).contains(draft.key))
            try changeElsewhere(draft.key, setText("other Mac again", at: 150))
            device.driver.fetch()
            XCTAssertFalse(deletes(device).contains(draft.key), "Not before the new words are saved here")
            settle(device, snapshot: snapshot)
            XCTAssertEqual(device.text(of: draft.id), "other Mac again")
            XCTAssertEqual(keptWords(device), ["first", "other Mac"])
            XCTAssertFalse(inZone(draft.key))
        }
    }

    /// The fetches had already passed the changed version: it is read by name.
    func testAChangedVersionReadByNameIsMergedToo() throws {
        try eachMode { snapshot in
            let device = try reopenAfterLostUpload([trip, photo, draft], trips: [trip.id], snapshot: snapshot)
            try changeElsewhere(draft.key, setText("other Mac", at: 100))
            resolve(device, trips: [], snapshot: snapshot)
            device.driver.send()
            XCTAssertEqual(device.text(of: draft.id), "other Mac")
            XCTAssertFalse(inZone(draft.key))
        }
    }

    /// Shared again before the removal went out: nothing leaves.
    func testSharedAgainAfterTheMergeStays() throws {
        for saved in [false, true] {
            try eachMode { snapshot in
                let device = try reopenAfterLostUpload([trip, photo, draft], trips: [trip.id], snapshot: snapshot)
                try changeElsewhere(draft.key, setText("other Mac", at: 100))
                resolve(device, trips: [], snapshot: snapshot)
                device.driver.fetch()
                if saved { device.coordinator.librarySaved() }
                resolve(device, trips: [trip.id], snapshot: snapshot)
                settle(device, trips: [trip.id], snapshot: snapshot)
                XCTAssertEqual(zoneCopy(draft.key)?.row.string("text"), "other Mac")
                XCTAssertEqual(device.text(of: draft.id), "other Mac")
            }
        }
    }

    // MARK: What stays

    /// Her photo in a trip still shared uses the place, tag and chapter that
    /// only this person's unshared trip used here.
    func testWhatHerSharedPhotoUsesStays() throws {
        try eachMode { snapshot in
            let still = F.trip("still")
            let place = F.place("spot", name: "Spot"), tag = F.tag("label", name: "Label")
            let mine = F.media("photo", trip: trip.id, place: place.id)
            let mineTagged = F.mediaTag(media: mine.id, tag: tag.id)
            let device = try reopenAfterLostUpload([trip, still, place, tag, mine, mineTagged],
                                                   trips: [trip.id, still.id], snapshot: snapshot)
            for key in [place.key, tag.key] {
                try changeElsewhere(key) { $0["name"] = .string("Renamed"); $0["updatedAt"] = .date(F.at(100)) }
            }
            var hers = F.media("hers", trip: still.id, place: place.id)
            hers["ownerAccountID"] = .string(F.partnerAccount)
            for row in [hers, F.mediaTag(media: hers.id, tag: tag.id)] {
                guard case .saved? = server.save(row, recordName: SyncRecordName.make(type: row.type, id: row.id), systemFields: nil)
                else { return XCTFail("The server should store her photo") }
            }
            // Her photo is known to the zone copy here, but not in the library.
            resolve(device, trips: [still.id], snapshot: snapshot)
            device.driver.fetch()
            device.local.remove(hers.key)
            for _ in 0..<3 {
                let rows = rows(of: device).filter { $0.key != hers.key }
                let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips([still.id]), records: rows)
                    .subtracting([place.key, tag.key])
                device.coordinator.updateSharedKeys(keys)
                device.driver.send()
            }
            XCTAssertTrue(inZone(place.key), "snapshot \(snapshot)")
            XCTAssertTrue(inZone(tag.key), "snapshot \(snapshot)")
            XCTAssertTrue(inZone(hers.key))
            XCTAssertFalse(inZone(mine.key))
            XCTAssertEqual(device.local.record(for: place.key)?.string("name"), "Renamed")
        }
    }

    /// This person's words on her photo stay with it, wherever the photo is
    /// known from.
    func testWordsOnHerPhotoStay() throws {
        try eachMode { snapshot in
            var hers = F.media("photo", trip: trip.id)
            hers["ownerAccountID"] = .string(F.partnerAccount)
            let device = try reopenAfterLostUpload([trip, hers, draft], trips: [trip.id], snapshot: snapshot)
            try changeElsewhere(draft.key, setText("other Mac", at: 100))
            resolve(device, trips: [], snapshot: snapshot)
            // The words come before their photo.
            let changed = try XCTUnwrap(zoneCopy(draft.key))
            device.coordinator.fetched(changed.row, recordName: changed.name, systemFields: changed.tag)
            device.coordinator.librarySaved()
            XCTAssertFalse(deletes(device).contains(draft.key))
            settle(device, snapshot: snapshot)
            XCTAssertEqual(zoneCopy(draft.key)?.row.string("text"), "other Mac")
        }
    }

    /// Moved elsewhere into another trip: it leaves with a trip that is not
    /// shared, and stays in one that is.
    func testAPhotoMovedElsewhereFollowsItsNewTrip() throws {
        for shared in [false, true] {
            try eachMode { snapshot in
                let other = F.trip("other")
                let trips: Set<String> = shared ? [other.id] : []
                let device = try reopenAfterLostUpload([trip, other, photo], trips: [trip.id, other.id], snapshot: snapshot)
                try changeElsewhere(photo.key) { $0["tripID"] = .reference("other"); $0["updatedAt"] = .date(F.at(100)) }
                resolve(device, trips: trips, snapshot: snapshot)
                settle(device, trips: trips, snapshot: snapshot)
                XCTAssertEqual(device.local.record(for: photo.key)?.string("tripID"), other.id, "shared \(shared)")
                XCTAssertEqual(inZone(photo.key), shared, "shared \(shared), snapshot \(snapshot)")
            }
        }
    }

    // MARK: Moved here, read before the first scope

    private enum Order: CaseIterable {
        /// The scope first; a fetch first; a fetch first, then quit before
        /// the scope; a fetch first with the queue lost when the app quit.
        case scopeFirst, fetchFirst, fetchTwiceAndQuit, queueLost
    }

    /// Opens the library `rows` on the state `lost` left, reads the zone and
    /// works out the scope in `order`, until nothing changes any more.
    private func reopen(_ rows: [SyncRecord], after lost: SimulatedDevice, trips: Set<String>,
                        order: Order, snapshot: Bool) throws -> SimulatedDevice {
        var settings = lost.coordinator.state.loadSettings()
        settings.scope = .selectedTrips(trips)
        try lost.coordinator.state.saveSettings(settings)
        if order == .queueLost { try lost.coordinator.state.savePending(SyncPendingQueue()) }
        var device = try open(rows, folder: lost.folder)
        if order != .scopeFirst { device.driver.fetch() }
        if order == .fetchTwiceAndQuit {
            device.coordinator.librarySaved()
            try device.coordinator.flush(force: true)
            device = try open(self.rows(of: device), folder: device.folder)
            device.driver.fetch()
        }
        // Offline once: nothing may be lost, or go out, on the retry.
        resolve(device, trips: trips, snapshot: snapshot)
        server.isReachable = false
        device.driver.sync()
        server.isReachable = true
        settle(device, trips: trips, snapshot: snapshot)
        return device
    }

    private func eachOrder(_ body: (Order, Bool, String) throws -> Void) rethrows {
        for order in Order.allCases {
            try eachMode { try body(order, $0, "\(order), snapshot \($0)") }
        }
    }

    private func moved(_ row: SyncRecord, to trip: String, at seconds: Double = 200) -> SyncRecord {
        var row = row
        row["tripID"] = .reference(trip)
        row["updatedAt"] = .date(F.at(seconds))
        return row
    }

    private func setDay(at seconds: Double) -> (inout SyncRecord) -> Void {
        { $0["localDayKey"] = .string("2023-11-15"); $0["updatedAt"] = .date(F.at(seconds)) }
    }

    /// A photo taken out of a trip that stays shared: a later change of its
    /// day on another device comes in, and does not bring it back.
    func testAPhotoMovedOutHereStaysOutInEveryOrder() throws {
        let secret = F.trip("secret"), words = F.memory("words", media: photo.id, text: "private", at: 210)
        for seconds in [100.0, 200, 300] {
            try eachOrder { order, snapshot, name in
                let lost = try reopenAfterLostUpload([trip, secret, photo], trips: [trip.id], snapshot: snapshot)
                try changeElsewhere(photo.key, setDay(at: seconds))
                let device = try reopen([trip, secret, moved(photo, to: secret.id), words], after: lost,
                                        trips: [trip.id], order: order, snapshot: snapshot)
                let here = device.local.record(for: photo.key)
                XCTAssertEqual(here?.string("tripID"), secret.id, "\(name), at \(seconds)")
                if seconds != 200 {
                    XCTAssertEqual(here?.string("localDayKey") == "2023-11-15", seconds > 200, "\(name), at \(seconds)")
                }
                XCTAssertFalse(inZone(photo.key), "\(name), at \(seconds)")
                XCTAssertTrue(server.records(of: .memory).isEmpty, "\(name), at \(seconds)")
                XCTAssertTrue(inZone(trip.key), name)
                XCTAssertTrue(device.coordinator.pending.isEmpty, name)
            }
        }
    }

    /// Words moved to a photo outside the share, and a comment moved to
    /// words there (`mediaID` and `memoryID`).
    func testWordsMovedOutHereStayOutInEveryOrder() throws {
        let secret = F.trip("secret"), other = F.media("other", trip: "secret")
        let apart = F.memory("apart", media: other.id, text: "apart")
        let comment = F.comment("comment", memory: draft.id, text: "first")
        let rows = [trip, secret, photo, other, apart]
        try eachOrder { order, snapshot, name in
            let lost = try reopenAfterLostUpload(rows + [draft, comment], trips: [trip.id], snapshot: snapshot)
            try changeElsewhere(draft.key, setText("other Mac", at: 300))
            try changeElsewhere(comment.key, setText("other Mac", at: 300))
            let device = try reopen(
                rows + [F.memory(draft.id, media: other.id, text: "private", at: 200),
                        F.comment(comment.id, memory: apart.id, text: "private", at: 200)],
                after: lost, trips: [trip.id], order: order, snapshot: snapshot
            )
            XCTAssertEqual(device.local.record(for: draft.key)?.string("mediaID"), other.id, name)
            XCTAssertEqual(device.local.record(for: comment.key)?.string("memoryID"), apart.id, name)
            XCTAssertEqual(device.text(of: draft.id), "other Mac", name)
            XCTAssertEqual(keptWords(device), ["private", "private"], name)
            XCTAssertFalse(inZone(draft.key), name)
            XCTAssertFalse(inZone(comment.key), name)
            XCTAssertTrue(server.records(of: .memoryRevision).isEmpty, name)
        }
    }

    /// Really moved elsewhere, not here: it follows, as before.
    func testAPhotoMovedOnlyElsewhereStillFollowsInEveryOrder() throws {
        let next = F.trip("next")
        for shared in [false, true] {
            try eachOrder { order, snapshot, name in
                let trips: Set<String> = shared ? [trip.id, next.id] : [trip.id]
                let lost = try reopenAfterLostUpload([trip, next, photo], trips: [trip.id, next.id], snapshot: snapshot)
                try changeElsewhere(photo.key) { $0 = self.moved($0, to: next.id, at: 100) }
                let device = try reopen([trip, next, photo], after: lost, trips: trips, order: order, snapshot: snapshot)
                XCTAssertEqual(device.local.record(for: photo.key)?.string("tripID"), next.id, "\(name), shared \(shared)")
                XCTAssertEqual(inZone(photo.key), shared, "\(name), shared \(shared)")
            }
        }
    }

    /// Moved on both sides: out of a private trip here nothing goes back into
    /// the share. Between shared trips the later move wins, as before.
    func testMovedOnBothSidesNeverSendsPrivateWords() throws {
        let next = F.trip("next"), secret = F.trip("secret"), third = F.trip("third")
        let words = F.memory("words", media: photo.id, text: "private", at: 210)
        for seconds in [100.0, 300] {
            try eachOrder { order, snapshot, name in
                let trips: Set<String> = [trip.id, next.id, third.id]
                let rows = [trip, next, secret, third]
                var lost = try reopenAfterLostUpload(rows + [photo], trips: trips, snapshot: snapshot)
                try changeElsewhere(photo.key) { $0 = self.moved($0, to: next.id, at: seconds) }
                var device = try reopen(rows + [moved(photo, to: secret.id), words], after: lost,
                                        trips: trips, order: order, snapshot: snapshot)
                XCTAssertEqual(device.local.record(for: photo.key)?.string("tripID"), secret.id, "\(name), at \(seconds)")
                XCTAssertTrue(server.records(of: .memory).isEmpty, "\(name), at \(seconds)")

                guard order != .queueLost else { return }
                server = InMemorySyncServer()
                lost = try reopenAfterLostUpload(rows + [photo], trips: trips, snapshot: snapshot)
                try changeElsewhere(photo.key) { $0 = self.moved($0, to: next.id, at: seconds) }
                device = try reopen(rows + [moved(photo, to: third.id)], after: lost,
                                    trips: trips, order: order, snapshot: snapshot)
                let winner = seconds > 200 ? next.id : third.id
                XCTAssertEqual(device.local.record(for: photo.key)?.string("tripID"), winner, "\(name), at \(seconds)")
                XCTAssertEqual(zoneCopy(photo.key)?.row.string("tripID"), winner, "\(name), at \(seconds)")
            }
        }
    }

    /// Moved on both sides, and elsewhere to a trip that is not shared
    /// either: the later move wins, as before.
    func testMovedOnBothSidesToPrivateTripsTakesTheLater() throws {
        let secret = F.trip("secret"), apart = F.trip("apart"), rows = [trip, secret, apart]
        for (seconds, winner) in [(100.0, secret.id), (300, apart.id)] {
            try eachMode { snapshot in
                let lost = try reopenAfterLostUpload(rows + [photo], trips: [trip.id], snapshot: snapshot)
                try changeElsewhere(photo.key) { $0 = self.moved($0, to: apart.id, at: seconds) }
                let device = try reopen(rows + [moved(photo, to: secret.id)], after: lost,
                                        trips: [trip.id], order: .scopeFirst, snapshot: snapshot)
                XCTAssertEqual(device.local.record(for: photo.key)?.string("tripID"), winner, "at \(seconds), snapshot \(snapshot)")
                XCTAssertFalse(inZone(photo.key), "at \(seconds), snapshot \(snapshot)")
            }
        }
    }

    /// The library had lost the photo when the scope was worked out. It comes
    /// back in a private trip (from this person's own zone) before the
    /// shared zone's changed copy is read.
    func testAPhotoBackInAPrivateTripAfterTheScopeLeavesTheZone() throws {
        let secret = F.trip("secret"), words = F.memory("words", media: photo.id, text: "private", at: 210)
        try eachMode { snapshot in
            let lost = try reopenAfterLostUpload([trip, secret, photo], trips: [trip.id], snapshot: snapshot)
            try changeElsewhere(photo.key, setDay(at: 300))
            try lost.coordinator.state.savePending(SyncPendingQueue())
            let device = try open([trip, secret], folder: lost.folder)
            resolve(device, trips: [trip.id], snapshot: snapshot)
            device.local.write(moved(photo, to: secret.id))
            device.local.write(words)
            settle(device, trips: [trip.id], snapshot: snapshot)
            XCTAssertEqual(device.local.record(for: photo.key)?.string("tripID"), secret.id, "snapshot \(snapshot)")
            XCTAssertFalse(inZone(photo.key), "snapshot \(snapshot)")
            XCTAssertTrue(server.records(of: .memory).isEmpty, "snapshot \(snapshot)")
        }
    }

    /// Moved between two shared trips and sent again, but refused, for a
    /// change elsewhere or for good. Then the new trip leaves the share.
    func testMovedBetweenSharedTripsAndRefusedStaysInEveryOrder() throws {
        let next = F.trip("next"), words = F.memory("words", media: photo.id, text: "private", at: 210)
        for forGood in [false, true] {
            try eachOrder { order, snapshot, name in
                let name = "\(name), for good \(forGood)"
                let both: Set<String> = [trip.id, next.id]
                let rows = [trip, next, moved(photo, to: next.id)]
                let lost = try reopenAfterLostUpload([trip, next, photo], trips: both, snapshot: snapshot)
                try changeElsewhere(photo.key, setDay(at: 300))
                let again = try open(rows, folder: lost.folder)
                resolve(again, trips: both, snapshot: snapshot)
                let sent = try XCTUnwrap(again.coordinator.outgoingBatch().first { $0.change.key == photo.key }, name)
                if forGood { again.coordinator.sendRefused(sent.change) }
                try again.coordinator.flush(force: true)
                let device = try reopen(rows + [words], after: again, trips: [trip.id], order: order, snapshot: snapshot)
                XCTAssertEqual(device.local.record(for: photo.key)?.string("tripID"), next.id, name)
                XCTAssertEqual(device.local.record(for: photo.key)?.string("localDayKey"), "2023-11-15", name)
                XCTAssertFalse(inZone(photo.key), name)
                XCTAssertTrue(server.records(of: .memory).isEmpty, name)
            }
        }
    }

    /// Sent again unchanged and refused for good: the first upload may have
    /// landed all the same. Then it is moved to a private trip here.
    func testRefusedUnchangedThenMovedOutHereStaysOutInEveryOrder() throws {
        let secret = F.trip("secret"), words = F.memory("words", media: photo.id, text: "private", at: 210)
        try eachOrder { order, snapshot, name in
            let lost = try reopenAfterLostUpload([trip, secret, photo], trips: [trip.id], snapshot: snapshot)
            resolve(lost, trips: [trip.id], snapshot: snapshot)
            for item in lost.coordinator.outgoingBatch() where item.change.key == photo.key {
                lost.coordinator.sendRefused(item.change)
            }
            try lost.coordinator.flush(force: true)
            let device = try reopen([trip, secret, moved(photo, to: secret.id), words], after: lost,
                                    trips: [trip.id], order: order, snapshot: snapshot)
            XCTAssertEqual(device.local.record(for: photo.key)?.string("tripID"), secret.id, name)
            XCTAssertFalse(inZone(photo.key), name)
            XCTAssertTrue(server.records(of: .memory).isEmpty, name)
        }
    }

    /// The same without a restart: the words on the photo, not touched here,
    /// leave the zone with it.
    func testRefusedUnchangedWordsLeaveWithTheirPhoto() throws {
        let secret = F.trip("secret")
        try eachMode { snapshot in
            let device = try reopenAfterLostUpload([trip, secret, photo, draft], trips: [trip.id], snapshot: snapshot)
            resolve(device, trips: [trip.id], snapshot: snapshot)
            for item in device.coordinator.outgoingBatch() { device.coordinator.sendRefused(item.change) }
            try changeElsewhere(draft.key, setText("other Mac", at: 300))
            device.local.write(moved(photo, to: secret.id))
            resolve(device, trips: [trip.id], snapshot: snapshot)
            settle(device, trips: [trip.id], snapshot: snapshot)
            XCTAssertEqual(device.local.record(for: photo.key)?.string("tripID"), secret.id, "snapshot \(snapshot)")
            XCTAssertEqual(device.text(of: draft.id), "other Mac", "snapshot \(snapshot)")
            XCTAssertFalse(inZone(photo.key), "snapshot \(snapshot)")
            XCTAssertFalse(inZone(draft.key), "snapshot \(snapshot)")
        }
    }

    /// The first save was answered with a conflict after a fetch had brought
    /// the zone's copy: from then on that copy says who moved the photo.
    func testAConflictAfterAFetchFollowsAMoveElsewhere() throws {
        let next = F.trip("next"), both: Set<String> = [trip.id, next.id]
        try eachMode { snapshot in
            let lost = try reopenAfterLostUpload([trip, next, photo], trips: both, snapshot: snapshot)
            try changeElsewhere(photo.key) { $0 = self.moved($0, to: next.id, at: 300) }
            var mine = moved(photo, to: next.id, at: 310)
            mine["localDayKey"] = .string("2023-11-15")
            let device = try open([trip, next, mine], folder: lost.folder)
            resolve(device, trips: both, snapshot: snapshot)
            let sent = try XCTUnwrap(device.coordinator.outgoingBatch().first { $0.change.key == photo.key })
            device.driver.fetch()
            try changeElsewhere(photo.key) { $0 = self.moved($0, to: self.trip.id, at: 400) }
            let zone = try XCTUnwrap(zoneCopy(photo.key))
            device.coordinator.saveConflicted(sent.change, serverRecord: zone.row, recordName: zone.name, systemFields: zone.tag)
            settle(device, trips: both, snapshot: snapshot)
            for row in [device.local.record(for: photo.key), zoneCopy(photo.key)?.row] {
                XCTAssertEqual(row?.string("tripID"), trip.id, "snapshot \(snapshot)")
                XCTAssertEqual(row?.string("localDayKey"), "2023-11-15", "snapshot \(snapshot)")
            }
        }
    }

    /// The answer is that the zone has another version: the photo stays in
    /// the shared trip it was moved to here, and the change comes in.
    func testAConflictDoesNotMoveThePhotoBack() throws {
        let next = F.trip("next"), both: Set<String> = [trip.id, next.id]
        try eachMode { snapshot in
            let lost = try reopenAfterLostUpload([trip, next, photo], trips: both, snapshot: snapshot)
            try changeElsewhere(photo.key, setDay(at: 300))
            let device = try open([trip, next, moved(photo, to: next.id)], folder: lost.folder)
            resolve(device, trips: both, snapshot: snapshot)
            device.driver.send()
            settle(device, trips: both, snapshot: snapshot)
            for row in [device.local.record(for: photo.key), zoneCopy(photo.key)?.row] {
                XCTAssertEqual(row?.string("tripID"), next.id, "snapshot \(snapshot)")
                XCTAssertEqual(row?.string("localDayKey"), "2023-11-15", "snapshot \(snapshot)")
            }
        }
    }

    /// The other person's photo is where they put it.
    func testHerPhotoIsNotHeldByAMoveHere() throws {
        let next = F.trip("next"), both: Set<String> = [trip.id, next.id]
        try eachOrder { order, snapshot, name in
            var hers = photo
            hers["ownerAccountID"] = .string(F.partnerAccount)
            let lost = try reopenAfterLostUpload([trip, next, hers], trips: both, snapshot: snapshot)
            try changeElsewhere(photo.key, setDay(at: 300))
            let rows = [trip, next, moved(hers, to: next.id)]
            // Right after the fetch, before a scope pass puts moves back.
            let early = try open(rows, folder: lost.folder)
            early.driver.fetch()
            XCTAssertEqual(early.local.record(for: photo.key)?.string("tripID"), trip.id, name)
            let device = try reopen(rows, after: lost, trips: both, order: order, snapshot: snapshot)
            XCTAssertEqual(device.local.record(for: photo.key)?.string("tripID"), trip.id, name)
            XCTAssertEqual(zoneCopy(photo.key)?.row.string("tripID"), trip.id, name)
        }
    }
}

/// A library that cannot take one kind of record.
final class RefusingStore: SyncLocalStore {
    private let rows: InMemorySyncLocalStore
    var refused: SyncRecordType?

    init(_ records: [SyncRecord]) { rows = InMemorySyncLocalStore(records) }

    func record(for key: SyncRecordKey) -> SyncRecord? { rows.record(for: key) }
    func apply(_ record: SyncRecord) { if record.type != refused { rows.apply(record) } }
    func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> { rows.applyDeletion(key) }
    func applyCheckingPresence(_ incoming: SyncRecord) -> Bool {
        guard incoming.type != refused else { return false }
        return rows.applyCheckingPresence(incoming)
    }
}
