import Foundation
@testable import MomentsCore
import Testing

@Suite("With whom things were shared")
struct ShareHistoryTests {
    private func day(_ number: Double) -> Date { Date(timeIntervalSince1970: 1_700_000_000 + number * 86_400) }

    /// One device of a person; `others` is what its library got from theirs.
    private struct Device {
        var own = ShareHistory()
        var others = ShareHistory()
        var whole: ShareHistory { ShareHistory(own.entries.union(others.entries)) }
        mutating func join(_ partner: String, _ date: Date) { own = ShareHistory(own.entries.union(whole.joining(partner, now: date, own: own))) }
        mutating func end(_ partner: String, _ date: Date) { own = ShareHistory(own.entries.union(whole.ending(partner, now: date, own: own))) }
        mutating func hear(from device: Device) { others = ShareHistory(others.entries.union(device.whole.entries)) }
    }

    @Test("What was made before a share ended stays with that partner, later things go to the next")
    func nextPartner() {
        var mac = Device()
        mac.join("a", day(1))
        #expect(mac.whole.concernsOnly("a"))
        mac.end("a", day(3))
        let alone: ShareHistory = mac.whole
        #expect([0, 1, 2, 3].allSatisfy { alone.partner(at: day($0)) == "a" })
        #expect(alone.partner(at: day(4)) == nil)
        mac.join("b", day(5))
        let history: ShareHistory = mac.whole
        for made in [0.0, 1, 2, 3] {
            #expect(history.holds(madeAt: day(made), from: "b"))
            #expect(history.holds(madeAt: day(made), from: nil))
            #expect(!history.holds(madeAt: day(made), from: "a"))
        }
        #expect(!history.holds(madeAt: day(4), from: "b"))
        #expect(!history.holds(madeAt: day(6), from: "b"))
        #expect(history.holds(madeAt: day(4), from: "a"))
        #expect(!history.concernsOnly("b"))
    }

    @Test("The same partner coming back gets everything of both times and the time between")
    func samePartnerAgain() {
        var mac = Device()
        mac.join("a", day(1))
        mac.end("a", day(2))
        mac.join("a", day(4))
        #expect([0, 1, 3, 5].allSatisfy { !mac.whole.holds(madeAt: day($0), from: "a") })
        #expect(mac.own.openPartner == "a")
        #expect(!mac.whole.hasEnded("a"))
        // With someone else between.
        mac.end("a", day(6)); mac.join("b", day(7)); mac.end("b", day(8)); mac.join("a", day(9))
        #expect(mac.whole.holds(madeAt: day(7.5), from: "a"))
        #expect(!mac.whole.holds(madeAt: day(8.5), from: "a"))
        #expect(mac.whole.holds(madeAt: day(5), from: "b"))
    }

    @Test("Saying the same again adds nothing")
    func repeated() {
        var mac = Device()
        mac.join("a", day(1)); mac.join("a", day(2))
        #expect(mac.own.entries.count == 1)
        mac.end("a", day(3)); mac.end("a", day(4))
        #expect(mac.own.entries.count == 2)
    }

    @Test("A device that hears late of the end leaves the next partner theirs")
    func lateEnd() {
        var mac = Device(), phone = Device()
        mac.join("a", day(1))
        phone.hear(from: mac); phone.join("a", day(1))
        mac.end("a", day(3)); mac.join("b", day(4))
        phone.end("a", day(6))
        phone.hear(from: mac); mac.hear(from: phone)
        #expect(mac.whole == phone.whole)
        #expect(mac.whole.partner(at: day(2)) == "a")
        #expect(mac.whole.partner(at: day(3.5)) == "b")
        #expect(mac.whole.partner(at: day(5)) == "b")
        #expect(mac.whole.partner(at: day(7)) == "b")
    }

    @Test("A late end of an earlier share leaves the one now with the same person open")
    func lateEndOfAnEarlierShare() {
        var mac = Device(), phone = Device()
        mac.join("a", day(1))
        phone.hear(from: mac); phone.join("a", day(1))
        mac.end("a", day(2)); mac.join("a", day(3))
        phone.hear(from: mac)
        phone.end("a", day(4))
        #expect(!phone.whole.hasEnded("a"))
    }

    @Test("An end counts although a newer device noted the same share later")
    func endAfterANewDeviceJoined() {
        var mac = Device(), phone = Device()
        mac.join("a", day(1))
        phone.join("a", day(2))
        mac.hear(from: phone)
        mac.end("a", day(3))
        #expect(mac.whole.hasEnded("a"))
        #expect(mac.whole.partner(at: day(4)) == nil)
    }

    @Test("A share from before this was kept covers everything until its end")
    func olderShare() {
        var mac = Device()
        mac.end("a", day(3))
        #expect(mac.whole.partner(at: day(0)) == "a")
        #expect(mac.whole.partner(at: day(4)) == nil)
        // Another device looked later, while somebody else was in the share.
        var phone = Device()
        mac.join("b", day(4)); phone.end("a", day(6)); mac.end("b", day(8)); mac.hear(from: phone)
        #expect(mac.whole.partner(at: day(7)) == "b")
        #expect(mac.whole.partner(at: day(2)) == "a")
        #expect(ShareHistory.formerPartner(among: ["a"], hadShare: false) == "a")
        #expect(ShareHistory.formerPartner(among: ["a", "b"], hadShare: false) == ShareHistory.unknownPartner)
        #expect(ShareHistory.formerPartner(among: [], hadShare: true) == ShareHistory.unknownPartner)
        #expect(ShareHistory.formerPartner(among: [], hadShare: false) == nil)
    }

    @Test("What was shared with somebody unknown goes to nobody, until another device knows who it was")
    func unknown() {
        var mac = Device(), phone = Device()
        mac.end(ShareHistory.unknownPartner, day(3))
        #expect(mac.whole.holds(madeAt: day(1), from: "a"))
        #expect(!mac.whole.concernsOnly("a"))
        phone.end("a", day(3))
        mac.hear(from: phone)
        #expect(!mac.whole.holds(madeAt: day(1), from: "a"))
        #expect(mac.whole.holds(madeAt: day(1), from: "b"))
    }

    @Test("Without an entry nothing is held")
    func empty() {
        #expect(!ShareHistory().holds(madeAt: day(1), from: nil))
        #expect(ShareHistory().concernsOnly(nil))
    }

    @Test("An entry's key says everything")
    func keys() {
        let entry = ShareHistory.Entry(.end, partner: "0a1b", at: Date(timeIntervalSince1970: 1_700_000_000.1234))
        #expect(entry.key == "moments.shareHistory.end.0a1b.1700000000123")
        #expect(ShareHistory.Entry(key: entry.key) == entry)
        #expect(ShareHistory.Entry(key: "moments.shareHistory.end.0a1b") == nil)
        #expect(ShareHistory.Entry(key: "moments.shareHistory.later.0a1b.1") == nil)
        #expect(ShareHistory.Entry(key: "moments.other.end.0a1b.1") == nil)
    }

    @Test("The list survives new settings and a restored library")
    func file() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ShareHistoryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let account: URL = SyncStateStore.accountFolder(root: folder, accountID: "me")
        let store = try SyncStateStore(folder: account)
        #expect(store.loadShareHistory() == nil)
        let entries: Set<ShareHistory.Entry> = [
            .init(.start, partner: "a", at: Date(timeIntervalSince1970: 1_700_000_000.1234)), .init(.end, partner: "a", at: day(2))
        ]
        try store.saveShareHistory(entries)
        #expect(store.loadShareHosts() == nil)
        try store.saveShareHosts(["a", "b"])
        try store.saveSettings(.init())
        for empty in [false, true] {
            try SyncStateStore.forgetProgressAfterRestore(root: folder, restoredAt: day(3), rebuildingEmptyLibrary: empty)
        }
        #expect(try SyncStateStore(folder: account).loadShareHistory() == entries)
        #expect(try SyncStateStore(folder: account).loadShareHosts() == ["a", "b"])
    }

    @Test("Only what a couple has whatever chapters are chosen counts, by when it was made")
    func dates() {
        func record(_ type: SyncRecordType, _ id: String = "x", _ fields: [String: SyncValue] = [:]) -> SyncRecord {
            SyncRecord(type: type, id: id, fields: fields.merging(["createdAt": .date(day(1)), "updatedAt": .date(day(2))]) { old, _ in old })
        }
        for type in [SyncRecordType.dailyMoment, .wishlistPlace, .timeCapsule, .milestoneDate] {
            #expect(ShareHistory.date(of: record(type)) == day(1))
        }
        #expect(ShareHistory.date(of: record(.timeCapsule, "x", ["mediaID": .string("photo")])) == nil)
        #expect(ShareHistory.date(of: record(.milestoneDate, ShareHistory.reusedDateID)) == day(2))
        #expect(ShareHistory.date(of: record(.memory)) == nil)
    }

    /// Runs `body` in a sync folder with the account `me` and, when named,
    /// earlier ones with their settings.
    private func former(
        _ others: Set<String>, joined: [String] = [], earlier: [String: SyncStateStore.Settings] = [:]
    ) throws -> String? {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("former-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SyncStateStore(folder: SyncStateStore.accountFolder(root: root, accountID: "me"))
        for (account, settings) in earlier {
            try SyncStateStore(folder: SyncStateStore.accountFolder(root: root, accountID: account)).saveSettings(settings)
        }
        for account in joined {
            let folder: URL = SyncStateStore.accountFolder(root: root, accountID: account)
            _ = try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: folder, role: .participant))
        }
        return store.formerPartner(among: others)
    }

    @Test("An older library, one account on this device")
    func olderLibrary() throws {
        #expect(try former([]) == nil)
        #expect(try former(["first"]) == "first")
        #expect(try former(["first"], joined: ["me"]) == "first")
        #expect(try former([], joined: ["me"]) == ShareHistory.unknownPartner)
        #expect(try former(["first", "second"]) == ShareHistory.unknownPartner)
    }

    @Test("An older library, several accounts on this device: any share was with somebody unknown")
    func olderLibraryOfSeveralAccounts() throws {
        #expect(try former(["before"], earlier: ["before": .init()]) == nil)
        #expect(try former(["before"], joined: ["before"], earlier: ["before": .init()]) == ShareHistory.unknownPartner)
        #expect(try former([], joined: ["me"], earlier: ["before": .init()]) == ShareHistory.unknownPartner)
        #expect(try former(["second"], earlier: ["before": .init(partnerAccountID: "first")]) == ShareHistory.unknownPartner)
        #expect(try former([], earlier: ["before": .init(partnerAccountID: "me", role: .owner)]) == ShareHistory.unknownPartner)
        #expect(try former(["first"], earlier: ["before": .init()]) == ShareHistory.unknownPartner)
    }

    @Test("Whether somebody was in the share made at a time")
    func somebodyInAShare() {
        let made = Date(timeIntervalSince1970: 1_000)
        let before = ShareHistory([
            .init(.start, partner: "a", at: made.addingTimeInterval(-20)), .init(.end, partner: "a", at: made.addingTimeInterval(-10))
        ])
        #expect(!ShareHistory().hadSomebody(since: made))
        #expect(!before.hadSomebody(since: made))
        #expect(ShareHistory(before.entries.union([.init(.start, partner: "b", at: made)])).hadSomebody(since: made))
        // From before this was kept: only the end has a time.
        let older = ShareHistory().ending("a", now: made.addingTimeInterval(5), own: ShareHistory())
        #expect(ShareHistory(older).hadSomebody(since: made))
        // Another device heard of the earlier share's end only after this one was made.
        let late = before.entries.union([.init(.end, partner: "a", at: made.addingTimeInterval(30))])
        #expect(!ShareHistory(late).hadSomebody(since: made))
    }
}
