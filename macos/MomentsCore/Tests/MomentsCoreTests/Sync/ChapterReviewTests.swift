import Foundation
import XCTest
@testable import MomentsCore

/// Written by the fifth and sixth reviews, each red before the repair after it.
final class ChapterReviewTests: XCTestCase {
    private typealias R = ChapterRecords
    private let server = ChapterServer()
    private let own = ChapterOwnZone()
    private lazy var mac = ChapterDevice(server, own)
    private lazy var phone = ChapterDevice(server, own)
    private func t(_ m: Double) -> Date { Date(timeIntervalSince1970: 1_000_000 + m * 60) }
    private func put(_ d: ChapterDevice, _ rs: SyncRecord...) { for r in rs { d.library[r.key] = r } }
    private func name(_ p: String, _ z: String) -> String { ChapterZone.recordName(.mediaItem, p, in: z) }
    @discardableResult private func pass(_ d: ChapterDevice, at m: Double) async throws -> ChapterShareWriter.Report {
        let now = t(m); let r = try await d.writer.pass(now: { now }); return try XCTUnwrap(r)
    }
    private func share(phoneKnows: Bool = true) async throws -> String {
        put(mac, R.trip("A", at: t(0)), R.trip("B", at: t(0)), R.photo("p", trip: "A", at: t(0)), R.photo("q", trip: "A", at: t(0)),
            R.words("w", "hello", photo: "p", at: t(0)), R.chapterWords("c", "chapter", key: "A", at: t(0)))
        let z = try await mac.writer.start(chapterID: "A", name: "Trip", photoIDs: ["p"], at: t(1))
        try await pass(mac, at: 1)
        if phoneKnows { try await pass(phone, at: 1) } else { own.sync(phone) }
        return z
    }
    private func deleteChapter(_ d: ChapterDevice) {
        // TripEdits.delete: photos to no chapter, the trip gone, its words kept.
        put(d, R.photo("p", trip: nil, at: t(2)), R.photo("q", trip: nil, at: t(2)))
        d.library[SyncRecordKey(.trip, "A")] = nil
    }

    // 1: no friend, no fault. The Mac is off after sharing.
    func testChapterDeletedOnADeviceThatNeverReadTheZone() async throws {
        let z = try await share(phoneKnows: false)
        deleteChapter(phone)
        for m in 3...6 { try await pass(phone, at: Double(m)) }
        XCTAssertEqual(server.shown(in: z), [], "deleted and moved in the library, own zone confirmed")
        do { try await phone.writer.stop(z) } catch { XCTFail("cannot stop: \(error)") }
    }
    // 1b: photo only trashed; a friend removed the title record
    func testFriendDeletesTitleAndNewDevice() async throws {
        let z = try await share(phoneKnows: false)
        server.friendDeletes(ChapterZone.recordName(.trip, "A", in: z), in: z)
        phone.library[SyncRecordKey(.mediaItem, "p")] = nil
        phone.library[SyncRecordKey(.memory, "w")] = nil
        for m in 3...6 { try await pass(phone, at: Double(m)) }
        XCTAssertFalse(server.shown(in: z).contains(name("p", z)), "photo deleted for good still shown")
        XCTAssertFalse(server.shown(in: z).contains("hello"), "words deleted still shown")
        let zones = try await phone.writer.zones().mapValues(\.chapterID)
        XCTAssertEqual(zones, [z: "A"])
        do { try await phone.writer.stop(z) } catch { XCTFail("cannot stop: \(error)") }
    }
    // 2
    func testBlindDeleteRemovesTheOwnersMark() async throws {
        let z = try await share()
        phone.fault = .lostAnswer
        try await phone.writer.add(photoIDs: ["q"], to: z, at: t(2))
        try await pass(phone, at: 2)
        phone.fault = .none
        XCTAssertTrue(server.shown(in: z).contains(name("q", z)))
        server.friendWrites(name("q", z), .mediaItem, ["updatedAt": .date(t(99))], in: z)
        phone.meanwhile[.save] = {
            try await self.mac.writer.takeOut(photoIDs: ["q"], from: z, at: self.t(3))
            try await self.pass(self.mac, at: 3)
            let left = try await self.mac.writer.waiting(in: z)
            XCTAssertEqual(left, [], "the Mac says: taken out")
            XCTAssertNotNil(self.server.records(z)?.first { $0.name == self.name("q", z) }?.mark)
        }
        for m in 4...7 { try await pass(phone, at: Double(m)); try await pass(mac, at: Double(m)) }
        XCTAssertFalse(server.shown(in: z).contains(name("q", z)), "taken out by hand and confirmed, back again")
    }
    // 3
    func testAnOldNameComesBack() async throws {
        let z = try await share()
        try await mac.writer.rename(z, to: "New")
        try await pass(mac, at: 2)
        let title = ChapterZone.recordName(.trip, "A", in: z)
        server.friendWrites(title, .trip, ["name": .string("x")], in: z)
        try await pass(phone, at: 3)
        for m in 4...5 { try await pass(mac, at: Double(m)); try await pass(phone, at: Double(m)) }
        XCTAssertNotEqual(server.records(z)?.first { $0.name == title }?.fields["name"], .string("Trip"))
        // Nobody restores a name from memory; naming it once more does.
        try await mac.writer.rename(z, to: "New")
        for m in 6...7 { try await pass(mac, at: Double(m)); try await pass(phone, at: Double(m)) }
        XCTAssertEqual(server.records(z)?.first { $0.name == title }?.fields["name"], .string("New"))
    }
    // 4
    func testChapterDeletedOnTheSharingDevice() async throws {
        let z = try await share()
        deleteChapter(mac)
        for m in 3...4 { try await pass(mac, at: Double(m)); try await pass(phone, at: Double(m)) }
        XCTAssertEqual(server.shown(in: z), [], "words on a chapter that is gone")
        XCTAssertEqual(server.names, [], "the zone goes as one, so nothing is left to be said")
    }
    // 5: one device, nobody else
    func testAddRefusedThoughNobodyTookItOut() async throws {
        let z = try await share()
        try await mac.writer.takeOut(photoIDs: ["p"], from: z, at: t(2))
        try await pass(mac, at: 2)
        try await mac.writer.add(photoIDs: ["p"], to: z, at: t(3))
        try await mac.writer.takeOut(photoIDs: ["p"], from: z, at: t(4))
        mac.fault = .refuse
        try await pass(mac, at: 4)
        mac.fault = .none
        try await mac.writer.add(photoIDs: ["p"], to: z, at: t(5))
        let r = try await pass(mac, at: 5)
        XCTAssertEqual(r.notAdded, [:])
        XCTAssertTrue(server.shown(in: z).contains(name("p", z)))
    }
    // 6
    func testNewSealedWordsAreCalledStillVisible() async throws {
        let z = try await share()
        mac.sendsOwnZone = false
        var s = R.words("n", "secret", photo: "p", at: t(2)); s.set("sealedUntilBothWritten", true)
        put(mac, s, R.chapterWords("ai", "ai", key: "A", source: "n", at: t(2)))
        let copy = try await mac.copy()
        let u = try await mac.writer.unconfirmed(in: z, lastRead: server.records(z)!, library: XCTUnwrap(copy))
        XCTAssertEqual(u.notRemoved, [], "never shared anywhere")
    }
    // 7: words sent, answer lost, then deleted; the page has the last good read
    func testLostAnswerThenDeleted() async throws {
        let z = try await share()
        let last = server.records(z)!
        mac.fault = .lostAnswer
        put(mac, R.words("n", "secret", photo: "p", at: t(2)))
        try await pass(mac, at: 2)
        mac.library[SyncRecordKey(.memory, "n")] = nil
        mac.fault = .refuse
        try await pass(mac, at: 3)
        XCTAssertTrue(server.shown(in: z).contains("secret"))
        let copy = try await mac.copy()
        let u = try await mac.writer.unconfirmed(in: z, lastRead: last, library: XCTUnwrap(copy))
        XCTAssertEqual(u.notRemoved, [ChapterZone.recordName(.memory, "n", in: z)])
    }

    // MARK: The sixth review

    private func word(_ id: String, _ z: String) -> String { ChapterZone.recordName(.memory, id, in: z) }
    private func shareWithWordsOnQ() async throws -> String {
        put(mac, R.words("wq", "on q", photo: "q", at: t(0)))
        return try await share()
    }
    private func unconfirmed(_ z: String, _ last: [ChapterZoneRecord]) async throws -> (notSent: Set<String>, notRemoved: Set<String>) {
        let copy = try await mac.copy()
        return try await mac.writer.unconfirmed(in: z, lastRead: last, library: XCTUnwrap(copy))
    }

    // A merge on the Mac (TripEdits.merge: photos move, trip record deleted).
    func testMergeOnOneDeviceEndsTheZoneOnTheOther() async throws {
        let z = try await shareWithWordsOnQ()
        server.friendWrites("Memory-friend", .memory, ["mediaID": .reference(name("p", z)), "text": .string("theirs")], in: z)
        mac.forgetsDeletions = true
        put(mac, R.photo("p", trip: "B", at: t(2)), R.photo("q", trip: "B", at: t(2)))
        mac.library[SyncRecordKey(.trip, "A")] = nil
        let onMac = try await pass(mac, at: 2)
        XCTAssertEqual(onMac.missing, [z], "the Mac asks")
        XCTAssertEqual(server.names, [z])
        let onPhone = try await pass(phone, at: 3)
        XCTAssertEqual(onPhone.missing, [z], "nobody deleted the chapter by hand")
        XCTAssertEqual(server.names, [z], "zone and the friend's words are gone")
    }

    // The read of the pass that sent p and its words is what the page has.
    func testAfterASuccessfulAddTakingOutHidesItsWords() async throws {
        let z = try await shareWithWordsOnQ()
        try await mac.writer.add(photoIDs: ["q"], to: z, at: t(2))
        let sent = try await pass(mac, at: 2)
        let last = try XCTUnwrap(sent.zones[z])
        XCTAssertTrue(server.shown(in: z).contains("on q"))
        try await mac.writer.takeOut(photoIDs: ["q"], from: z, at: t(3))
        mac.isOnline = false
        let u = try await unconfirmed(z, last)
        XCTAssertTrue(u.notRemoved.contains(name("q", z)))
        XCTAssertTrue(u.notRemoved.contains(word("wq", z)), "friends still see the words")
    }
    func testAfterASuccessfulAddNewWordsAreNotSaidToWait() async throws {
        let z = try await shareWithWordsOnQ()
        try await mac.writer.add(photoIDs: ["q"], to: z, at: t(2))
        let sent = try await pass(mac, at: 2)
        let last = try XCTUnwrap(sent.zones[z])
        mac.isOnline = false
        put(mac, R.words("wq", "on q, edited", photo: "q", at: t(3)), R.words("n", "new on q", photo: "q", at: t(3)))
        let u = try await unconfirmed(z, last)
        XCTAssertTrue(u.notSent.contains(word("n", z)), "friends don't have the new words")
        XCTAssertTrue(u.notSent.contains(word("wq", z)), "friends don't have the edit")
        let fresh = try await unconfirmed(z, server.records(z)!)
        XCTAssertEqual(fresh.notSent, [word("n", z), word("wq", z)])
    }

    // Deleted by hand, the zone's end fails, the deletion is undone.
    func testUndoneDeletionStillEnds() async throws {
        let z = try await shareWithWordsOnQ()
        mac.library[SyncRecordKey(.trip, "A")] = nil
        put(mac, R.photo("p", trip: nil, at: t(2)))
        mac.meanwhile[.library] = { self.mac.isOnline = false }
        try await pass(mac, at: 2)
        mac.isOnline = true
        put(mac, R.trip("A", at: t(3)), R.photo("p", trip: "A", at: t(3)))
        try await pass(mac, at: 3)
        XCTAssertEqual(server.names, [z])
    }

    // Merged away before the zone was made.
    func testMissingBeforeTheZoneExists() async throws {
        put(mac, R.trip("A", at: t(0)), R.photo("p", trip: "A", at: t(0)))
        mac.sendsOwnZone = false
        let z = try await mac.writer.start(chapterID: "A", name: "Trip", photoIDs: ["p"], at: t(1))
        try await pass(mac, at: 1)
        mac.forgetsDeletions = true
        mac.library[SyncRecordKey(.trip, "A")] = nil
        mac.sendsOwnZone = true
        let r = try await pass(mac, at: 2)
        XCTAssertEqual(r.missing, [z])
    }

    // iCloud refuses to make the zone (full, busy): never made, nobody stopped it.
    func testARefusedZoneIsTriedAgain() async throws {
        put(mac, R.trip("A", at: t(0)), R.photo("p", trip: "A", at: t(0)))
        let z = try await mac.writer.start(chapterID: "A", name: "Trip", photoIDs: ["p"], at: t(1))
        mac.meanwhile[.library] = { self.mac.isOnline = false }
        try await pass(mac, at: 1)
        mac.isOnline = true
        let r = try await pass(mac, at: 2)
        XCTAssertEqual(r.gone, [])
        XCTAssertEqual(server.names, [z])
    }
}
