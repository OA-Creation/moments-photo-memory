import Foundation
import XCTest
@testable import MomentsCore

/// Nobody else reads words before the person who writes them is done
/// (``UnfinishedWords``). He writes on his iPhone or his Mac; she reads.
final class UnfinishedWordsTests: XCTestCase {
    private typealias F = SyncFixtures
    private let words = SyncRecordKey(.memory, "m")
    private var sharedZone: InMemorySyncServer!
    private var hisZone: InMemorySyncServer!
    private var hisMac: ModelDevice!
    private var hisPhone: ModelDevice!
    private var herMac: ModelDevice!
    private var writing: UnfinishedWords!

    /// Trip "a" is shared and has a memory on photo "p"; photo "q" has none.
    /// Trip "s" is private, with a memory on photo "r".
    override func setUpWithError() throws {
        sharedZone = InMemorySyncServer()
        hisZone = InMemorySyncServer()
        writing = UnfinishedWords()
        hisMac = try ModelDevice(kind: .mac, isOwner: true, sharedZone: sharedZone, ownZone: hisZone, records: [
            F.trip("a"), F.media("p", trip: "a"), F.media("q", trip: "a"), F.memory("m", media: "p", text: "old", at: 10),
            F.trip("s"), F.media("r", trip: "s"), F.memory("private", media: "r", text: "kept", at: 10)
        ])
        hisMac.sharedTrips = ["a"]
        // As in the app: the shared zone follows the own one.
        SyncCoordinator.join(shared: hisMac.shared.coordinator, own: hisMac.own.coordinator)
        hisPhone = try ModelDevice(kind: .phone, isOwner: true, sharedZone: sharedZone, ownZone: hisZone)
        herMac = try ModelDevice(kind: .mac, isOwner: false, sharedZone: sharedZone, ownZone: InMemorySyncServer())
        settle()
        XCTAssertEqual(herMac.text(of: "m"), "old")
        XCTAssertEqual(hisPhone.text(of: "m"), "old")
    }

    private func settle() {
        for _ in 0..<4 {
            hisMac.macSync()
            hisPhone.phoneSync()
            herMac.macSync()
        }
    }

    private func write(on device: ModelDevice) { device.links.forEach { $0.coordinator.unfinishedWords = writing } }

    /// An autosave, as the editors do it: named first, then in the library.
    private func autosave(_ text: String, id: String = "m", photo: String = "p", at seconds: Double, on device: ModelDevice, box: String = "box") {
        writing.typed(in: box)
        let row: SyncRecord = F.memory(id, media: photo, text: text, at: seconds)
        writing.willSave([row.key], in: box)
        device.kind == .phone ? device.phoneWrite(row) : device.macEdit(row)
    }

    private func everyWordInICloud() -> [String] {
        [sharedZone!, hisZone!].flatMap { $0.records(of: .memory) + $0.records(of: .memoryRevision) }.compactMap { $0.string("text") }
    }

    // MARK: Writing

    func testANewMemoryFromThePhoneArrivesOnlyWhenItIsFinished() {
        write(on: hisPhone)
        autosave("half a", id: "n", photo: "q", at: 20, on: hisPhone)
        settle()
        XCTAssertNil(herMac.text(of: "n"))
        XCTAssertNil(hisMac.text(of: "n"), "his Mac would pass it on")
        autosave("half a sentence", id: "n", photo: "q", at: 30, on: hisPhone)
        settle()
        XCTAssertFalse(everyWordInICloud().contains { $0.hasPrefix("half") })
        XCTAssertTrue(writing.left("box"))
        settle()
        XCTAssertEqual(herMac.text(of: "n"), "half a sentence")
        XCTAssertEqual(hisMac.text(of: "n"), "half a sentence")
        XCTAssertTrue(hisPhone.nothingQueued)
    }

    /// The control: without the list, the half sentence goes out.
    func testWithoutTheListAPauseSendsHalfASentence() {
        autosave("half a", id: "n", photo: "q", at: 20, on: hisPhone)
        settle()
        XCTAssertEqual(herMac.text(of: "n"), "half a")
    }

    func testSheKeepsTheOldWordsWhileHeEditsOnEitherDevice() {
        for device in [hisPhone!, hisMac!] {
            let before: String? = herMac.text(of: "m")
            let start: Double = device.kind == .phone ? 20 : 40
            write(on: device)
            autosave("unfin", at: start, on: device)
            settle()
            XCTAssertEqual(herMac.text(of: "m"), before)
            XCTAssertFalse(everyWordInICloud().contains("unfin"))
            autosave("done on \(device.kind)", at: start + 5, on: device)
            writing.left("box")
            settle()
            XCTAssertEqual(herMac.text(of: "m"), "done on \(device.kind)")
        }
    }

    /// Other changes made meanwhile do not wait.
    func testOnlyTheWordsBeingWrittenWait() {
        write(on: hisMac)
        autosave("unfin", at: 20, on: hisMac)
        hisMac.macEdit(F.memory("n", media: "q", text: "finished", at: 21))
        settle()
        XCTAssertEqual(herMac.text(of: "n"), "finished")
        XCTAssertEqual(herMac.text(of: "m"), "old")
    }

    // MARK: Deleting

    /// Typed, paused, cleared, left. One pass takes the memory away from her,
    /// though the held save was still in the queue; also on her photo, where
    /// the scope does not notice.
    func testLeavingAnEmptiedBoxDeletesTheMemoryInOnePass() throws {
        herMac.macEdit(F.media("hers", trip: "a"))
        settle()
        hisMac.macEdit(F.memory("on hers", media: "hers", text: "old", at: 10))
        settle()
        XCTAssertEqual(herMac.text(of: "on hers"), "old")
        write(on: hisMac)
        for (id, photo) in [("m", "p"), ("on hers", "hers")] {
            autosave("unfin", id: id, photo: photo, at: 20, on: hisMac)
            hisMac.macSync()
            // The pause after clearing puts the earlier words back.
            autosave("old", id: id, photo: photo, at: 21, on: hisMac)
            hisMac.macSync()
            herMac.macSync()
            XCTAssertEqual(herMac.text(of: id), "old")
            hisMac.local.remove(SyncRecordKey(.memory, id))
            writing.left("box")
            hisMac.macSync()
            herMac.macSync()
            XCTAssertNil(herMac.text(of: id), id)
        }
        settle()
        XCTAssertTrue(hisMac.nothingQueued)
        XCTAssertNil(hisMac.text(of: "on hers"), "it does not come back")
    }

    /// Edited and deleted while the own zone is still being read: nothing is
    /// deleted yet, but the tidy-up afterwards is asked for and does it.
    func testADeletionAfterAnUnsentEditWaitsForTheWholeOwnZone() {
        write(on: hisMac)
        let own = hisMac.own.coordinator
        own.zoneIsComplete = false
        own.waitedForWholeZone = false
        autosave("unfin", at: 20, on: hisMac)
        own.reconcile(localRecords: Array(hisMac.local.records.values))
        XCTAssertFalse(own.waitedForWholeZone)
        XCTAssertTrue(own.pending.hasPendingSave(words))
        hisMac.local.remove(words)
        writing.left("box")
        own.reconcile(localRecords: Array(hisMac.local.records.values))
        XCTAssertTrue(own.waitedForWholeZone)
        XCTAssertFalse(own.pending.keys(for: .delete).contains(words))
        own.zoneIsComplete = true
        own.reconcile(localRecords: Array(hisMac.local.records.values))
        XCTAssertTrue(own.pending.keys(for: .delete).contains(words))
        settle()
        XCTAssertNil(hisPhone.text(of: "m"))
    }

    func testOnThePhoneAnEmptiedBoxDeletesTheMemoryWhenItIsLeft() {
        write(on: hisPhone)
        autosave("unfin", at: 20, on: hisPhone)
        settle()
        writing.left("box")
        hisPhone.phoneDelete(words)
        settle()
        XCTAssertNil(herMac.text(of: "m"))
        XCTAssertFalse(everyWordInICloud().contains("unfin"))
    }

    // MARK: A box nobody types in

    func testAnIdleBoxCountsAsFinishedUntilTheNextKeystroke() throws {
        write(on: hisPhone)
        let start = Date()
        autosave("left open", at: 20, on: hisPhone)
        let due: Date = try XCTUnwrap(writing.nextIdleRelease())
        XCTAssertEqual(due.timeIntervalSince(start), UnfinishedWords.idleLimit, accuracy: 5)
        XCTAssertTrue(writing.holds(words, now: due.addingTimeInterval(-1)))
        for link in hisPhone.links { link.driver.send(now: due) }
        settle()
        XCTAssertEqual(herMac.text(of: "m"), "left open")
        writing.typed(in: "box", now: due.addingTimeInterval(60))
        XCTAssertTrue(writing.holds(words, now: due.addingTimeInterval(61)))
    }

    // MARK: Two boxes

    func testTwoWindowsOnOneMemoryAndTwoMemoriesAtOnce() {
        write(on: hisMac)
        autosave("from two windows", at: 20, on: hisMac, box: "grid")
        writing.willSave([words], in: "viewer")
        autosave("another", id: "n", photo: "q", at: 20, on: hisMac, box: "other")
        writing.left("grid")
        settle()
        XCTAssertEqual(herMac.text(of: "m"), "old", "still open in the viewer")
        XCTAssertNil(herMac.text(of: "n"))
        writing.left("other")
        settle()
        XCTAssertEqual(herMac.text(of: "m"), "old")
        XCTAssertEqual(herMac.text(of: "n"), "another")
        writing.left("viewer")
        settle()
        XCTAssertEqual(herMac.text(of: "m"), "from two windows")
    }

    // MARK: Other ways out

    /// The chapter is shared for the first time while its memory is written:
    /// the photo goes, the words follow when they are finished.
    func testSharingTheChapterMeanwhileSendsThePhotoWithoutTheWords() {
        write(on: hisMac)
        autosave("unfin", id: "private", photo: "r", at: 20, on: hisMac)
        hisMac.sharedTrips = ["a", "s"]
        settle()
        XCTAssertTrue(herMac.has(.mediaItem, "r"))
        XCTAssertNil(herMac.text(of: "private"))
        XCTAssertFalse(everyWordInICloud().contains("unfin"))
        writing.left("box")
        settle()
        XCTAssertEqual(herMac.text(of: "private"), "unfin")
    }

    /// Another change of the photo itself carries none of its words.
    func testThePhotosOwnRecordDoesNotCarryTheWords() throws {
        write(on: hisMac)
        autosave("unfin", at: 20, on: hisMac)
        var photo: SyncRecord = try XCTUnwrap(hisMac.local.record(for: SyncRecordKey(.mediaItem, "p")))
        photo["localDayKey"] = .string("2024-01-02")
        photo["updatedAt"] = .date(F.at(21))
        hisMac.macEdit(photo)
        settle()
        XCTAssertEqual(herMac.local.record(for: photo.key)?.string("localDayKey"), "2024-01-02")
        let everything: String = [sharedZone!, hisZone!].flatMap { zone in SyncRecordType.allCases.flatMap { zone.records(of: $0) } }
            .map { "\($0.fields)" }.joined()
        XCTAssertFalse(everything.contains("unfin"))
    }

    /// The zones are read again from the start, and a phone compares its
    /// whole library with them.
    func testReadingAndSendingEverythingAgainKeepsThemBack() throws {
        for device in [hisMac!, hisPhone!] {
            write(on: device)
            autosave("unfin \(device.kind)", at: device.kind == .mac ? 20 : 30, on: device)
            for link in device.links {
                let again = InMemorySyncDriver(coordinator: link.coordinator, server: link.server)
                again.fetch()
                again.send()
            }
            device.kind == .phone ? device.phoneCatchUp() : device.macSync()
            settle()
            XCTAssertEqual(herMac.text(of: "m"), "old")
            XCTAssertEqual(device.text(of: "m"), "unfin \(device.kind)")
            XCTAssertFalse(everyWordInICloud().contains { $0.hasPrefix("unfin") })
        }
    }

    /// A finished edit from his other device meets the one being written: the
    /// merge may keep half a sentence as an earlier version, which waits too.
    func testAVersionKeptByAMergeWaitsWithItsMemory() {
        write(on: hisMac)
        autosave("unfin", at: 20, on: hisMac)
        hisPhone.phoneWrite(F.memory("m", media: "p", text: "finished elsewhere", at: 30))
        settle()
        XCTAssertFalse(everyWordInICloud().contains("unfin"))
        XCTAssertTrue(hisMac.local.records.values.contains { $0.string("text") == "unfin" }, "nothing typed is lost")
        writing.left("box")
        settle()
        XCTAssertTrue(hisMac.nothingQueued)
    }

    /// Taking the photo out of the share never waits for a box.
    func testLeavingTheShareDoesNotWait() {
        write(on: hisMac)
        autosave("unfin", at: 20, on: hisMac)
        settle()
        hisMac.sharedTrips = []
        settle()
        XCTAssertTrue(sharedZone.records(of: .memory).isEmpty)
        XCTAssertTrue(sharedZone.records(of: .mediaItem).isEmpty)
        XCTAssertFalse(everyWordInICloud().contains("unfin"))
    }

    // MARK: The app ends

    /// The app is killed in the middle of a word. The list is gone, the queue
    /// on disk is not: the next launch sends the words.
    func testAfterTheAppWasKilledTheNextLaunchSendsTheWords() throws {
        let folder: URL = F.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = InMemorySyncLocalStore(Array(hisPhone.local.records.values))
        func launch() throws -> (SyncCoordinator, InMemorySyncDriver) {
            let coordinator = SyncCoordinator(
                accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
                state: try SyncStateStore(folder: folder), database: .privateDatabase, local: library
            )
            coordinator.unfinishedWords = UnfinishedWords()
            coordinator.isPhoneMode = true
            return (coordinator, InMemorySyncDriver(coordinator: coordinator, server: sharedZone))
        }
        var (coordinator, driver) = try launch()
        driver.fetch()
        coordinator.unfinishedWords?.willSave([words], in: "box")
        library.write(F.memory("m", media: "p", text: "killed here", at: 20))
        coordinator.localRecordChanged(words)
        driver.send()
        try coordinator.flush()
        XCTAssertFalse(everyWordInICloud().contains("killed here"))
        (coordinator, driver) = try launch()
        driver.send()
        herMac.macSync()
        XCTAssertEqual(herMac.text(of: "m"), "killed here")
    }

    // MARK: The list

    func testABoxIsGoneOnceItIsLeft() {
        writing.typed(in: "box")
        XCTAssertFalse(writing.left("box"), "nothing was saved, so nothing waited")
        writing.willSave([words], in: "box")
        XCTAssertTrue(writing.left("box"))
        XCTAssertFalse(writing.left("box"))
        XCTAssertFalse(writing.holds(words))
        XCTAssertNil(writing.nextIdleRelease())
    }

    /// An editor must know when the words it finds in the library may be with
    /// others already.
    func testTypingSaysWhenASittingStarts() {
        let start = Date()
        XCTAssertTrue(writing.typed(in: "box", now: start))
        XCTAssertFalse(writing.typed(in: "box", now: start.addingTimeInterval(599)))
        XCTAssertTrue(writing.typed(in: "box", now: start.addingTimeInterval(599 + 600)))
        XCTAssertFalse(writing.typed(in: "box", now: start.addingTimeInterval(1_200)))
        writing.leaveAll()
        XCTAssertTrue(writing.typed(in: "box", now: start.addingTimeInterval(1_201)))
    }

    func testLeavingABoxAsksForASyncOnlyWhenSomethingWaited() {
        let list: UnfinishedWords = writing
        var asked = 0
        let observer = NotificationCenter.default.addObserver(forName: UnfinishedWords.released, object: nil, queue: nil) { note in
            if note.object as? UnfinishedWords === list { asked += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        writing.typed(in: "box")
        writing.left("box")
        XCTAssertEqual(asked, 0)
        writing.willSave([words], in: "box")
        writing.left("box")
        writing.left("box")
        XCTAssertEqual(asked, 1)
    }

    /// Words that must never go stay, whatever else counts as finished.
    func testPinnedWordsWaitUntilTheirBoxIsLeft() {
        writing.willSave([words], in: "box")
        writing.pin("box")
        writing.leaveAll()
        XCTAssertTrue(writing.holds(words, now: Date().addingTimeInterval(86_400)))
        XCTAssertNil(writing.nextIdleRelease())
        write(on: hisPhone)
        hisPhone.phoneWrite(F.memory("m", media: "p", text: "only for a circle", at: 20))
        settle()
        XCTAssertEqual(hisPhone.shared.coordinator.savesBeingWritten(), [words])
        XCTAssertFalse(everyWordInICloud().contains("only for a circle"))
        XCTAssertTrue(writing.left("box"))
        XCTAssertFalse(writing.holds(words))
    }

    /// Words being written are not "waiting to be sent"; anything else is.
    /// Sending what one person's zone waits for lets go of nobody else's words.
    func testOnlyTheBoxesOneZoneWaitsForAreLeft() {
        let writing = UnfinishedWords()
        let one = SyncRecordKey(.memory, "one"), other = SyncRecordKey(.memory, "other"), pinned = SyncRecordKey(.memory, "pinned")
        for key in [one, other, pinned] { writing.willSave([key], in: key.id) }
        writing.pin("pinned")
        writing.leave(holding: [])
        XCTAssertTrue(writing.holds(one))
        writing.leave(holding: [SyncRecordKey(.memoryRevision, "one:1"), pinned])
        XCTAssertFalse(writing.holds(one), "Its earlier version waited")
        XCTAssertTrue(writing.holds(other))
        XCTAssertTrue(writing.holds(pinned))
        writing.willSave([one], in: "one")
        XCTAssertTrue(writing.holds(one), "Typed on: held again")
    }

    func testOnlyOtherChangesCountAsWaiting() {
        let queue: SyncCoordinator = hisPhone.shared.coordinator
        write(on: hisPhone)
        XCTAssertFalse(queue.hasChangesToSend())
        autosave("unfin", at: 20, on: hisPhone)
        XCTAssertEqual(queue.savesBeingWritten(), [words])
        XCTAssertFalse(queue.hasChangesToSend())
        hisPhone.phoneWrite(F.memory("n", media: "q", text: "finished", at: 21))
        XCTAssertTrue(queue.hasChangesToSend())
        settle()
        XCTAssertFalse(queue.hasChangesToSend())
        writing.leaveAll()
        XCTAssertTrue(queue.savesBeingWritten().isEmpty)
        XCTAssertTrue(queue.hasChangesToSend())
    }

    /// A second window finishes the memory and keeps the first one's half
    /// sentence as an earlier version: the first box still holds that.
    func testAnEarlierVersionWaitsForEveryBoxThatWritesTheMemory() {
        let list = UnfinishedWords()
        let memory = SyncRecordKey(.memory, "m")
        let version = SyncRecordKey(.memoryRevision, "v")
        list.typed(in: "first")
        list.willSave([memory], in: "first")
        list.typed(in: "second")
        list.willKeep(version, of: memory)
        list.left("second")
        XCTAssertTrue(list.holds(version))
        list.left("first")
        XCTAssertFalse(list.holds(version))
    }
}
