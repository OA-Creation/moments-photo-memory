import Foundation
import XCTest
@testable import MomentsCore

/// Written by the fifth review, against the version before the last repair.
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
}
