import Foundation
import XCTest
@testable import MomentsCore

/// Sharing one chapter with friends: what goes out, and what a second device,
/// a crash or a friend's change can do to it.
final class ChapterShareTests: XCTestCase {
    private typealias R = ChapterRecords
    private let server = ChapterServer()
    private let ownZone = ChapterOwnZone()
    private lazy var mac = ChapterDevice(server, ownZone)
    private lazy var phone = ChapterDevice(server, ownZone)

    private let w = SyncRecordKey(.memory, "w")

    private func t(_ minute: Double) -> Date { Date(timeIntervalSince1970: 1_000_000 + minute * 60) }
    private func put(_ device: ChapterDevice, _ records: SyncRecord...) { for record in records { device.library[record.key] = record } }
    private func name(_ photo: String, _ zone: String) -> String { ChapterZone.recordName(.mediaItem, photo, in: zone) }

    @discardableResult
    private func pass(_ device: ChapterDevice, at minute: Double) async throws -> ChapterShareWriter.Report {
        let now = t(minute)
        let report = try await device.writer.pass(now: { now })
        return try XCTUnwrap(report)
    }

    /// The Mac shares chapter A with photo p and the words on it; the phone is up to date.
    private func share(words: Bool = true) async throws -> String {
        put(mac, R.trip("A", at: t(0)), R.trip("B", at: t(0)), R.photo("p", trip: "A", at: t(0)), R.photo("q", trip: "A", at: t(0)))
        if words { put(mac, R.words("w", "hello", photo: "p", at: t(0))) }
        let zone = try await mac.writer.start(chapterID: "A", name: "Trip", photoIDs: ["p"], at: t(1))
        try await pass(mac, at: 1)
        try await pass(phone, at: 1)
        return zone
    }

    // MARK: What may go

    /// Every type and field that exists, each with a value of its own: only the
    /// listed ones reach the zone, whatever the record rests on.
    func testOnlyListedFieldsOfListedTypesGo() async throws {
        for type in SyncRecordType.allCases {
            var record = SyncRecord(type: type, id: "secret-id")
            for field in type.spec.fields {
                switch field.kind {
                case .string: record.fields[field.name] = .string("secret-\(field.name)")
                case .reference: record.fields[field.name] = .reference("p")
                case .int: record.fields[field.name] = .int(7)
                case .double: record.fields[field.name] = .double(7)
                case .bool: record.fields[field.name] = .bool(false)
                case .date: record.fields[field.name] = .date(t(3))
                case .data: record.fields[field.name] = .data(Data("secret".utf8))
                case .asset: record.fields[field.name] = .asset(SyncAssetRef(sha256: "secret", byteCount: 1, pixelWidth: 1, pixelHeight: 1))
                }
            }
            for field in ["ownerAccountID", "authorAccountID", "accountID"] where type.spec.field(field) != nil { record.set(field, R.me) }
            if type == .mediaItem { record.setReference("tripID", "A"); record.fields["deletedAt"] = nil; record.fields["dailySourceJSON"] = nil }
            if type == .collectionMemory { record.set("scopeRaw", "trip"); record.set("scopeKey", "A"); record.fields["sourceNoteID"] = nil }
            var acts = [ChapterAct(kind: .add, photoID: "p", at: t(1), number: 1)]
            acts.append(ChapterAct(kind: .add, photoID: "secret-id", at: t(1), number: 2))
            let picture = SyncAssetRef(sha256: "small", byteCount: 1, pixelWidth: 1, pixelHeight: 1)
            let plan = ChapterPlan(
                zoneName: "z", chapterID: "A", title: "Trip", acts: acts, zone: [],
                library: ChapterLibraryCopy(records: [R.photo("p", trip: "A", at: t(0)), record], notYet: [], stillInOwnZone: [], deletedChapters: []), previews: ["p": picture, "secret-id": picture], now: t(5)
            )
            var types: [SyncRecordType] = []
            for case .save(let name, let type, let fields, _, _) in (plan.removals + plan.updates + plan.additions).flatMap({ $0 }) {
                types.append(type)
                XCTAssertTrue(Set(fields.keys).isSubset(of: ChapterAllowList.fields[type] ?? []), "\(type)")
                XCTAssertFalse(name.contains("secret"))
                for (field, value) in fields where value.stringValue?.contains("secret") == true { XCTAssertEqual(field, "text", "\(type)") }
            }
            let extra: [SyncRecordType] = type == .mediaItem ? [.mediaItem, .previewAsset] : [.memory, .collectionMemory].contains(type) ? [type] : []
            XCTAssertEqual(types.sorted { $0.rawValue < $1.rawValue }, ([.trip, .mediaItem, .previewAsset] + extra).sorted { $0.rawValue < $1.rawValue })
        }
        for (type, fields) in ChapterAllowList.fields { XCTAssertTrue(fields.isSubset(of: type.spec.fieldNames), "\(type)") }
    }

    func testOnlyMyOwnPhotosAndTypedWordsGo() async throws {
        var daily = R.photo("daily", trip: "A", at: t(0))
        daily.set("dailySourceJSON", "{}")
        var sealed = R.words("s", "sealed", photo: "p", at: t(0))
        sealed.set("sealedUntilBothWritten", true)
        put(mac, daily, sealed, R.trip("A", at: t(0)), R.photo("p", trip: "A", at: t(0)), R.photo("theirs", trip: "A", owner: "_x", at: t(0)),
            R.photo("unowned", trip: "A", owner: nil, at: t(0)), R.photo("elsewhere", trip: "B", at: t(0)), R.words("m", "mine", photo: "p", at: t(0)),
            R.words("x", "partner", photo: "p", author: "_x", at: t(0)), R.words("e", "on another photo", photo: "elsewhere", at: t(0)),
            R.chapterWords("c", "chapter", key: "A", at: t(0)), R.chapterWords("ai", "ai", key: "A", source: "n", at: t(0)),
            R.chapterWords("kept", "rewritten ai", key: "A", source: "kept:n", at: t(0)), R.chapterWords("day", "day", scope: "day", key: "2026-01-01", at: t(0)))
        let zone = try await mac.writer.start(
            chapterID: "A", name: "Trip", photoIDs: ["p", "daily", "theirs", "unowned", "elsewhere", "missing"], at: t(1)
        )
        try await pass(mac, at: 1)
        XCTAssertEqual(server.shown(in: zone), [name("p", zone), "mine", "chapter"])
        let left = try await mac.writer.waiting(in: zone)
        XCTAssertEqual(left, [])
    }

    func testAPhotoInTwoChaptersLeavesOnlyOne() async throws {
        let first = try await share()
        put(mac, R.photo("p", trip: "B", at: t(2)))
        let second = try await mac.writer.start(chapterID: "B", name: "Other", photoIDs: ["p"], at: t(3))
        XCTAssertNotEqual(name("p", first), name("p", second))
        try await pass(mac, at: 3)
        XCTAssertEqual(server.shown(in: first), [])
        XCTAssertEqual(server.shown(in: second), [name("p", second), "hello"])
        try await mac.writer.takeOut(photoIDs: ["p"], from: second, at: t(4))
        try await pass(mac, at: 4)
        XCTAssertEqual(server.shown(in: second), [])
    }

    // MARK: Words follow the library

    /// Words written on a photo that is shared already go by themselves, but
    /// never half of them.
    func testHalfWrittenWordsDoNotGo() async throws {
        let zone = try await share()
        let new = SyncRecordKey(.memory, "n")
        for (key, text) in [(w, "hello, and th"), (new, "a new me")] {
            mac.writing.typed(in: "box")
            mac.writing.willSave([key], in: "box")
            put(mac, R.words(key.id, text, photo: "p", at: t(2)))
        }
        // The box is left while the pass is on its way with the half words.
        mac.meanwhile[.library] = { self.mac.writing.left("box") }
        try await pass(mac, at: 2)
        XCTAssertEqual(server.shown(in: zone), [name("p", zone), "hello"])
        put(mac, R.words("w", "hello, and thanks", photo: "p", at: t(3)), R.words("n", "a new memory", photo: "p", at: t(3)))
        try await pass(mac, at: 3)
        XCTAssertEqual(server.shown(in: zone), [name("p", zone), "hello, and thanks", "a new memory"])
        mac.writing.typed(in: "box")
        mac.writing.willSave([w], in: "box")
        try await mac.writer.takeOut(photoIDs: ["p"], from: zone, at: t(4))
        try await pass(mac, at: 4)
        XCTAssertEqual(server.shown(in: zone), [], "taking out does not wait for a box")
    }

    /// Each way the words must leave, also while they are being written. The
    /// zone keeps no word of the text, not only a mark that hides it.
    func testWordsLeaveTheZone() async throws {
        let ways: [(String, (ChapterDevice, String) async throws -> Void)] = [
            ("sealed", { mac, _ in
                var sealed = R.words("w", "hello", photo: "p", at: self.t(2))
                sealed.set("sealedUntilBothWritten", true)
                self.put(mac, sealed)
            }),
            ("deleted", { mac, _ in mac.library[self.w] = nil }),
            ("emptied", { mac, _ in self.put(mac, R.words("w", " ", photo: "p", at: self.t(2))) }),
            ("photo moved to another chapter", { mac, _ in self.put(mac, R.photo("p", trip: "B", at: self.t(2))) }),
            ("photo moved to no chapter", { mac, _ in self.put(mac, R.photo("p", trip: nil, at: self.t(2))) }),
            ("photo in Recently Deleted", { mac, _ in
                var photo = R.photo("p", trip: "A", at: self.t(2))
                photo.set("deletedAt", self.t(2))
                self.put(mac, photo)
            }),
            ("photo deleted for good", { mac, _ in mac.library[SyncRecordKey(.mediaItem, "p")] = nil }),
            ("photo taken out", { mac, zone in try await mac.writer.takeOut(photoIDs: ["p"], from: zone, at: self.t(2)) })
        ]
        for (way, leave) in ways {
            for isWriting in [false, true] {
                let server = ChapterServer()
                let mac = ChapterDevice(server, ChapterOwnZone())
                put(mac, R.trip("A", at: t(0)), R.photo("p", trip: "A", at: t(0)), R.words("w", "hello", photo: "p", at: t(0)))
                let zone = try await mac.writer.start(chapterID: "A", name: "Trip", photoIDs: ["p"], at: t(1))
                try await pass(mac, at: 1)
                XCTAssertTrue(server.shown(in: zone).contains("hello"), way)
                if isWriting {
                    mac.writing.typed(in: "box")
                    mac.writing.willSave([w], in: "box")
                }
                try await leave(mac, zone)
                try await pass(mac, at: 3)
                let texts = (server.records(zone) ?? []).compactMap { $0.fields["text"] }
                XCTAssertEqual(texts, [], "\(way), writing: \(isWriting)")
            }
        }
    }

    /// The phone cannot know yet that the words were sealed, and adds their
    /// photo again: they go out, the Mac said so, and they leave again.
    func testSealedWordsLeaveOnceEveryDeviceCanKnow() async throws {
        let zone = try await share()
        mac.sendsOwnZone = false
        var sealed = R.words("w", "hello", photo: "p", at: t(2))
        sealed.set("sealedUntilBothWritten", true)
        put(mac, sealed)
        try await pass(mac, at: 2)
        XCTAssertEqual(server.shown(in: zone), [name("p", zone)])
        let copy = try await mac.copy()
        let now = try await mac.writer.unconfirmed(in: zone, lastRead: server.records(zone)!, library: XCTUnwrap(copy))
        XCTAssertEqual(now.notRemoved, [ChapterZone.recordName(.memory, "w", in: zone)])
        try await pass(phone, at: 3)
        mac.sendsOwnZone = true
        for device in [mac, phone] { try await pass(device, at: 4) }
        XCTAssertEqual(server.shown(in: zone), [name("p", zone)])
    }

    // MARK: Two devices, one out of date

    func testAnOfflineDevicesOlderAddDoesNotBringAPhotoBack() async throws {
        let zone = try await share()
        phone.isOnline = false
        try await phone.writer.add(photoIDs: ["p", "q"], to: zone, at: t(2))
        try await mac.writer.takeOut(photoIDs: ["p"], from: zone, at: t(3))
        try await pass(mac, at: 3)
        phone.isOnline = true
        try await pass(phone, at: 9)
        XCTAssertEqual(server.shown(in: zone), [name("q", zone)])
        try await phone.writer.add(photoIDs: ["p"], to: zone, at: t(10))
        try await pass(phone, at: 10)
        XCTAssertEqual(server.shown(in: zone), [name("q", zone), name("p", zone), "hello"])
    }

    /// A device whose own zone could not be read to its end knows nothing.
    func testAnUnreadOwnZoneNeitherOverwritesNorTakesOut() async throws {
        let zone = try await share()
        let new = ChapterDevice(server, ownZone)
        for device in [phone, new] {
            device.readsOwnZone = false
            put(device, R.trip("A", at: t(0)), R.photo("p", trip: "B", at: t(9)), R.words("w", "old", photo: "p", at: t(9)))
            try await pass(device, at: 3)
            XCTAssertEqual(server.shown(in: zone), [name("p", zone), "hello"])
        }
    }

    /// The photo was last changed on a device whose clock is ahead. Moving,
    /// deleting and editing on the others must not look older.
    func testWrongClocksKeepNothingIn() async throws {
        let ways: [(String, (ChapterDevice) -> Void)] = [
            ("moved", { self.put($0, R.photo("p", trip: "B", at: self.t(-5000))) }),
            ("trashed", { mac in
                var photo = R.photo("p", trip: "A", at: self.t(-5000))
                photo.set("deletedAt", self.t(-5000))
                self.put(mac, photo)
            }),
            ("sealed", { mac in
                var sealed = R.words("w", "hello", photo: "p", at: self.t(-5000))
                sealed.set("sealedUntilBothWritten", true)
                self.put(mac, sealed)
            }),
            ("edited", { self.put($0, R.words("w", "better", photo: "p", at: self.t(-5000))) })
        ]
        for (way, change) in ways {
            let server = ChapterServer(), own = ChapterOwnZone()
            let mac = ChapterDevice(server, own), phone = ChapterDevice(server, own)
            put(mac, R.trip("A", at: t(0)), R.photo("p", trip: "A", at: t(9000)), R.words("w", "hello", photo: "p", at: t(9000)))
            let zone = try await mac.writer.start(chapterID: "A", name: "Trip", photoIDs: ["p"], at: t(1))
            for device in [mac, phone] { try await pass(device, at: 1) }
            change(phone)
            try await pass(phone, at: -5000)
            let expected: Set<String> = way == "sealed" ? [name("p", zone)] : way == "edited" ? [name("p", zone), "better"] : []
            XCTAssertEqual(server.shown(in: zone), expected, way)
        }
        // An add noted before a take-out, by a clock far ahead.
        let zone = try await share()
        phone.isOnline = false
        try await phone.writer.add(photoIDs: ["p"], to: zone, at: t(9000))
        try await mac.writer.takeOut(photoIDs: ["p"], from: zone, at: t(-5000))
        try await pass(mac, at: -5000)
        phone.isOnline = true
        let report = try await pass(phone, at: 9001)
        XCTAssertEqual(server.shown(in: zone), [])
        XCTAssertEqual(report.notAdded, [zone: [name("p", zone)]])
        try await phone.writer.add(photoIDs: ["p"], to: zone, at: t(-9000))
        try await pass(phone, at: -9000)
        XCTAssertEqual(server.shown(in: zone), [name("p", zone), "hello"], "it saw the mark this time")
    }

    func testDeletedWordsStayGoneAndNewerOnesStay() async throws {
        let zone = try await share()
        // Neither the Mac's deletion nor the phone's edit is in the own zone yet.
        for device in [mac, phone] { device.sendsOwnZone = false }
        mac.library[w] = nil
        put(phone, R.words("w", "newer", photo: "p", at: t(4)))
        try await pass(phone, at: 4)
        XCTAssertEqual(server.shown(in: zone), [name("p", zone), "hello"], "nothing goes before the own zone has it")
        try await pass(mac, at: 5)
        try await pass(phone, at: 5)
        XCTAssertEqual(server.shown(in: zone), [name("p", zone)])
        for device in [mac, phone] { device.sendsOwnZone = true }
        for minute in 6...7 { for device in [mac, phone] { try await pass(device, at: Double(minute)) } }
        XCTAssertEqual(mac.library[w]?.string("text"), "newer")
        XCTAssertEqual(server.shown(in: zone), [name("p", zone), "newer"])
    }

    /// The phone put the words into the zone and is off since; the Mac knows
    /// them from the own zone alone.
    func testWordsOfAnotherDeviceDeletedHereGo() async throws {
        let zone = try await share()
        put(phone, R.words("n", "secret", photo: "p", at: t(2)))
        try await pass(phone, at: 2)
        ownZone.sync(mac)
        for key in [SyncRecordKey(.memory, "n"), SyncRecordKey(.mediaItem, "p")] {
            XCTAssertNotNil(mac.library[key])
            mac.library[key] = nil
            try await pass(mac, at: 3)
            XCTAssertEqual(server.shown(in: zone), key.type == .memory ? [name("p", zone), "hello"] : [])
        }
    }

    /// The Mac still has words that were just deleted on the phone, and shares them.
    func testWordsDeletedWhileAnotherDeviceSharesThemGo() async throws {
        let zone = try await share(words: false)
        let words = SyncRecordKey(.memory, "wq")
        put(mac, R.words("wq", "secret", photo: "q", at: t(1)))
        ownZone.sync(mac)
        ownZone.sync(phone)
        try await mac.writer.add(photoIDs: ["q"], to: zone, at: t(2))
        mac.meanwhile[.save] = {
            self.phone.library[words] = nil
            try await self.pass(self.phone, at: 3)
        }
        for minute in 4...5 { try await pass(mac, at: Double(minute)); try await pass(phone, at: Double(minute)) }
        XCTAssertEqual(server.shown(in: zone), [name("p", zone), name("q", zone)])
    }

    // MARK: Interrupted, unreadable, gone

    func testAnActIsWaitingUntilICloudConfirms() async throws {
        let zone = try await share()
        try await mac.writer.takeOut(photoIDs: ["p"], from: zone, at: t(2))
        for fault in [ChapterServer.Fault.refuse, .lostAnswer] {
            mac.fault = fault
            let report = try await pass(mac, at: 3)
            XCTAssertEqual(report.failed, [zone])
            mac.restart()
            let waiting = try await mac.writer.waiting(in: zone)
            XCTAssertEqual(waiting.map(\.photoID), ["p"])
        }
        mac.fault = .none
        try await pass(mac, at: 4)
        let waiting = try await mac.writer.waiting(in: zone)
        XCTAssertEqual(waiting, [])
        XCTAssertEqual(server.shown(in: zone), [])
    }

    func testAnUnreadLibraryAddsNothingButTakesOut() async throws {
        let zone = try await share()
        mac.readsOwnZone = false
        put(mac, R.words("w", "edited", photo: "p", at: t(2)))
        try await mac.writer.add(photoIDs: ["q"], to: zone, at: t(2))
        try await pass(mac, at: 2)
        XCTAssertEqual(server.shown(in: zone), [name("p", zone), "hello"])
        try await mac.writer.takeOut(photoIDs: ["p"], from: zone, at: t(3))
        try await pass(mac, at: 3)
        XCTAssertEqual(server.shown(in: zone), [])
        mac.readsOwnZone = true
        try await pass(mac, at: 4)
        XCTAssertEqual(server.shown(in: zone), [name("q", zone)])
    }

    func testAnUnreadableFileSendsNothingAndIsKept() async throws {
        let zone = try await share()
        let file = mac.folder.appendingPathComponent("chapters-with-friends.json")
        try Data("{".utf8).write(to: file)
        mac.restart()
        do { try await mac.writer.takeOut(photoIDs: ["p"], from: zone); XCTFail("refused") } catch { XCTAssertEqual(error as? ChapterShareWriter.Failure, .unreadable) }
        do { _ = try await mac.writer.pass(); XCTFail("refused") } catch { XCTAssertEqual(error as? ChapterShareWriter.Failure, .unreadable) }
        XCTAssertEqual(try Data(contentsOf: file), Data("{".utf8))
    }

    func testAStoppedChapterIsNotMadeAgain() async throws {
        let zone = try await share()
        phone.isOnline = false
        try await phone.writer.add(photoIDs: ["q"], to: zone, at: t(2))
        try await mac.writer.stop(zone)
        mac.isOnline = false
        do { try await pass(mac, at: 2); XCTFail("offline") } catch {}
        var known = try await mac.writer.zones().mapValues(\.chapterID)
        XCTAssertEqual(known, [zone: "A"], "not done before iCloud says so")
        mac.isOnline = true
        try await pass(mac, at: 3)
        known = try await mac.writer.zones().mapValues(\.chapterID)
        XCTAssertEqual(known, [:])
        phone.isOnline = true
        let report = try await pass(phone, at: 4)
        XCTAssertEqual(report.gone, [zone])
        XCTAssertEqual(server.names, [])
    }

    func testAPhotoWithoutAPictureWaits() async throws {
        let zone = try await share()
        mac.hasPreviews = false
        try await mac.writer.add(photoIDs: ["q"], to: zone, at: t(2))
        try await pass(mac, at: 2)
        XCTAssertEqual(server.records(zone)?.contains { $0.name == name("q", zone) }, false)
        mac.hasPreviews = true
        try await pass(mac, at: 3)
        XCTAssertEqual(server.shown(in: zone), [name("p", zone), name("q", zone), "hello"])
    }

    func testAnInterruptedFirstShareLosesNoWords() async throws {
        put(mac, R.trip("A", at: t(0)))
        for index in 0..<150 { put(mac, R.photo("p\(index)", trip: "A", at: t(0)), R.words("w\(index)", "text \(index)", photo: "p\(index)", at: t(0))) }
        let zone = try await mac.writer.start(chapterID: "A", name: "Trip", photoIDs: (0..<150).map { "p\($0)" }, at: t(1))
        mac.savesLeft = 2
        try await pass(mac, at: 1)
        XCTAssertNotEqual(server.shown(in: zone).count, 300)
        mac.savesLeft = .max
        mac.restart()
        try await pass(mac, at: 2)
        XCTAssertEqual(server.shown(in: zone).count, 300)
    }

    func testAnythingDoneDuringAPassWaitsForTheNext() async throws {
        let zone = try await share()
        put(mac, R.photo("m", trip: "B", at: t(0)), R.chapterWords("c", "chapter", key: "B", at: t(0)))
        mac.meanwhile[.library] = {
            self.put(self.mac, R.photo("m", trip: "A", at: self.t(2)), R.words("n", "new", photo: "p", at: self.t(2)))
            try await self.mac.writer.add(photoIDs: ["m"], to: zone, at: self.t(2))
            try await self.mac.writer.takeOut(photoIDs: ["p"], from: zone, at: self.t(2))
        }
        try await pass(mac, at: 2)
        XCTAssertEqual(server.shown(in: zone), [], "taking out does not wait")
        var other = ""
        mac.meanwhile[.zoneNames] = { other = try await self.mac.writer.start(chapterID: "B", name: "B", photoIDs: [], at: self.t(3)) }
        try await pass(mac, at: 3)
        XCTAssertEqual(server.shown(in: zone), [name("m", zone)])
        try await pass(mac, at: 4)
        XCTAssertEqual(server.shown(in: other), ["chapter"])
    }

    func testARefusedPictureKeepsNothingElseBack() async throws {
        let zone = try await share()
        put(mac, R.photo("r", trip: "A", at: t(0)))
        try await mac.writer.add(photoIDs: ["r"], to: zone, at: t(2))
        try await pass(mac, at: 2)
        mac.refusesPictures = true
        put(mac, R.words("n", "new", photo: "r", at: t(3)))
        try await mac.writer.add(photoIDs: ["q"], to: zone, at: t(3))
        try await mac.writer.takeOut(photoIDs: ["p"], from: zone, at: t(3))
        try await pass(mac, at: 3)
        XCTAssertEqual(server.shown(in: zone), [name("r", zone), "new"])
        let waiting = try await mac.writer.waiting(in: zone)
        XCTAssertEqual(waiting.map(\.photoID), ["q"])
    }

    /// Offline: the page compares the library with the zone as last read.
    func testWhatICloudHasNotConfirmedIsSaid() async throws {
        let zone = try await share()
        let words = { (id: String) in ChapterZone.recordName(.memory, id, in: zone) }
        func unconfirmed() async throws -> (notSent: Set<String>, notRemoved: Set<String>) {
            let copy = try await mac.copy()
            return try await mac.writer.unconfirmed(in: zone, lastRead: server.records(zone)!, library: XCTUnwrap(copy))
        }
        var now = try await unconfirmed()
        XCTAssertEqual(now.notSent.union(now.notRemoved), [])
        mac.fault = .refuse
        mac.library[w] = nil
        put(mac, R.words("n", "new", photo: "p", at: t(2)))
        try await mac.writer.add(photoIDs: ["q"], to: zone, at: t(2))
        try await pass(mac, at: 2)
        mac.restart()
        now = try await unconfirmed()
        XCTAssertEqual(now.notSent, [words("n"), name("q", zone), ChapterZone.preview(ofPhoto: name("q", zone))])
        XCTAssertEqual(now.notRemoved, [words("w")])
        try await mac.writer.takeOut(photoIDs: ["p"], from: zone, at: t(3))
        now = try await unconfirmed()
        XCTAssertEqual(now.notRemoved, [words("w"), name("p", zone)])
        mac.fault = .none
        for minute in 4...5 { try await pass(mac, at: Double(minute)) }
        now = try await unconfirmed()
        XCTAssertEqual(now.notSent.union(now.notRemoved), [])
        XCTAssertEqual(server.shown(in: zone), [name("q", zone)])
    }

    /// The phone has newer words that friends don't have yet. The Mac deletes
    /// or seals them, and the phone does not know: they may still go out.
    func testWordsAnotherDeviceMayStillSendAreNotSaidToBeGone() async throws {
        let zone = try await share()
        put(mac, R.words("w", "secret", photo: "p", at: t(2)), R.words("n", "secret too", photo: "p", at: t(2)))
        put(mac, R.words("x", "partner", photo: "p", author: "_x", at: t(2)), R.photo("b", trip: "B", at: t(2)), R.words("y", "in B", photo: "b", at: t(2)))
        for device in [mac, phone] { ownZone.sync(device) }
        mac.sendsOwnZone = false
        mac.library[w] = nil
        var sealed = R.words("n", "secret too", photo: "p", at: t(3))
        sealed.set("sealedUntilBothWritten", true)
        put(mac, sealed)
        // Neither is of this chapter's: the partner's words, and another chapter's.
        put(mac, R.words("x", "partner again", photo: "p", author: "_x", at: t(3)))
        mac.library[SyncRecordKey(.memory, "y")] = nil
        try await pass(mac, at: 3)
        let names = Set(["w", "n"].map { ChapterZone.recordName(.memory, $0, in: zone) })
        var copy = try await mac.copy()
        var now = try await mac.writer.unconfirmed(in: zone, lastRead: server.records(zone)!, library: XCTUnwrap(copy))
        XCTAssertEqual(now.notRemoved, names)
        try await pass(phone, at: 4)
        mac.sendsOwnZone = true
        for device in [mac, phone] { try await pass(device, at: 5) }
        copy = try await mac.copy()
        now = try await mac.writer.unconfirmed(in: zone, lastRead: server.records(zone)!, library: XCTUnwrap(copy))
        XCTAssertEqual(now.notRemoved, [])
        XCTAssertEqual(server.shown(in: zone), [name("p", zone)])
    }

    /// iCloud is full for long: what was deleted is deleted once.
    func testNothingIsSentAgainWhileAnAddWaits() async throws {
        let zone = try await share()
        mac.refusesPictures = true
        try await mac.writer.add(photoIDs: ["q"], to: zone, at: t(2))
        mac.library[w] = nil
        try await pass(mac, at: 2)
        XCTAssertEqual(server.shown(in: zone), [name("p", zone)])
        let sent = server.everySave.count
        for minute in 3...6 { try await pass(mac, at: Double(minute)) }
        XCTAssertEqual(server.everySave.count, sent)
    }

    // MARK: Friends write to the zone

    func testWhatAFriendChangesIsEmptiedAndNeverReadBack() async throws {
        let zone = try await share()
        let before = mac.library
        let words = ChapterZone.recordName(.memory, "w", in: zone)
        server.friendWrites(words, .memory, ["mediaID": .reference(name("p", zone)), "text": .string("not mine"), "updatedAt": .date(t(99))], in: zone)
        XCTAssertEqual(server.shown(in: zone), [name("p", zone)], "a friend's app does not show it as mine")
        let report = try await pass(mac, at: 2)
        XCTAssertEqual(report.altered, [zone: 1])
        XCTAssertEqual(server.shown(in: zone), [name("p", zone), "hello"], "mine again")
        server.friendWrites(name("p", zone), .mediaItem, ["updatedAt": .date(t(99))], in: zone)
        try await pass(mac, at: 3)
        XCTAssertEqual(server.shown(in: zone), [])
        try await mac.writer.add(photoIDs: ["p"], to: zone, at: t(4))
        try await pass(mac, at: 4)
        XCTAssertEqual(server.shown(in: zone), [name("p", zone), "hello"], "put back by hand")
        server.friendDeletes(name("p", zone), in: zone)
        server.friendWrites("Memory-friend", .memory, ["mediaID": .reference(name("p", zone)), "text": .string("theirs")], in: zone)
        try await pass(mac, at: 5)
        XCTAssertEqual(mac.library, before)
        XCTAssertEqual(server.records(zone)?.first { $0.name == "Memory-friend" }?.fields["text"], .string("theirs"), "a friend's own words stay")
    }

    func testARecordAFriendMadeUnderMyNameGivesWay() async throws {
        let zone = try await share()
        server.friendWrites(name("q", zone), .mediaItem, ["updatedAt": .date(t(99))], in: zone)
        try await mac.writer.add(photoIDs: ["q"], to: zone, at: t(2))
        let report = try await pass(mac, at: 2)
        XCTAssertEqual(report.notAdded, [zone: [name("q", zone)]], "no older add may follow a deletion")
        try await mac.writer.add(photoIDs: ["q"], to: zone, at: t(3))
        try await pass(mac, at: 3)
        XCTAssertEqual(server.shown(in: zone), [name("p", zone), name("q", zone), "hello"])
    }

    /// A friend with a changed app deletes or replaces single records of mine.
    func testWhatAFriendBreaksIsRemovedOrPutBackByHand() async throws {
        let zone = try await share()
        let photo = name("p", zone), picture = ChapterZone.preview(ofPhoto: name("p", zone))
        func records(_ type: SyncRecordType) -> [ChapterZoneRecord] { (server.records(zone) ?? []).filter { $0.type == type } }
        server.friendWrites(photo, .mediaItem, ["updatedAt": .date(t(2))], in: zone)
        try await mac.writer.add(photoIDs: ["p"], to: zone, at: t(3))
        for minute in 4...5 { try await pass(mac, at: Double(minute)) }
        XCTAssertEqual(server.shown(in: zone), [photo, "hello"], "added by hand after the change")
        server.friendDeletes(photo, in: zone)
        try await pass(mac, at: 5)
        XCTAssertEqual(records(.previewAsset), [], "no picture without its photo")
        try await mac.writer.add(photoIDs: ["p"], to: zone, at: t(6))
        try await pass(mac, at: 6)
        XCTAssertEqual(server.shown(in: zone), [photo, "hello"])
        try await mac.writer.takeOut(photoIDs: ["p"], from: zone, at: t(7))
        server.friendDeletes(picture, in: zone)
        server.friendWrites(picture, .previewAsset, [:], in: zone)
        try await pass(mac, at: 7)
        XCTAssertNil(records(.mediaItem).first?.fields["latitude"])
        server.friendWrites(photo, .mediaItem, ["deletedAt": .date(t(99))], in: zone)
        let words = ChapterZone.recordName(.memory, "w", in: zone)
        try await mac.writer.add(photoIDs: ["p"], to: zone, at: t(8))
        server.friendDeletes(words, in: zone)
        server.friendWrites(words, .memory, ["mediaID": .reference(photo), "text": .string("not mine")], in: zone)
        let report = try await pass(mac, at: 8)
        XCTAssertEqual(server.shown(in: zone), [])
        XCTAssertEqual(report.notAdded, [zone: [photo]], "the mark it saw is gone; by hand once more")
        try await mac.writer.add(photoIDs: ["p"], to: zone, at: t(9))
        for minute in 9...10 { try await pass(mac, at: Double(minute)) }
        XCTAssertEqual(server.shown(in: zone), [photo, "hello"])
        XCTAssertEqual(records(.memory).map(\.isMadeByMe), [true])
        // The changed photo is cleaned up while the owner adds it by hand.
        server.friendWrites(photo, .mediaItem, ["updatedAt": .date(t(99))], in: zone)
        mac.meanwhile[.library] = { try await self.mac.writer.add(photoIDs: ["p"], to: zone, at: self.t(10)) }
        for minute in 11...13 { try await pass(mac, at: Double(minute)) }
        XCTAssertEqual(server.shown(in: zone), [photo, "hello"])
        // A type a chapter does not have, under the names of mine.
        for name in [photo, words, ChapterZone.recordName(.trip, "A", in: zone)] {
            server.friendDeletes(name, in: zone)
            server.friendWrites(name, nil, [:], in: zone)
        }
        try await mac.writer.add(photoIDs: ["q"], to: zone, at: t(14))
        try await mac.writer.takeOut(photoIDs: ["p"], from: zone, at: t(14))
        for minute in 14...15 {
            let report = try await pass(mac, at: Double(minute))
            XCTAssertEqual(report.failed, [])
        }
        XCTAssertEqual(server.shown(in: zone), [name("q", zone)])
        XCTAssertEqual((server.records(zone) ?? []).filter { $0.type == nil }.map(\.name), [ChapterZone.recordName(.trip, "A", in: zone)], "only naming it touches the name")
    }

    func testAnAddThatDoesNotComeInIsSaid() async throws {
        let zone = try await share()
        try await phone.writer.add(photoIDs: ["p"], to: zone, at: t(2))
        try await mac.writer.takeOut(photoIDs: ["p"], from: zone, at: t(3))
        try await pass(mac, at: 3)
        let report = try await pass(phone, at: 4)
        XCTAssertEqual(report.notAdded, [zone: [name("p", zone)]])
    }

    /// A chapter that is only missing is asked about: nothing goes in or out.
    func testAMissingChapterIsAskedAbout() async throws {
        let zone = try await share()
        let new = ChapterDevice(server, ownZone)
        ownZone.sync(new)
        new.library[SyncRecordKey(.trip, "A")] = nil
        new.library[SyncRecordKey(.memory, "w")] = nil
        new.sendsOwnZone = false
        ownZone.sync(new)
        new.forgetsDeletions = true
        try await pass(new, at: 2)
        try await new.writer.add(photoIDs: ["q"], to: zone, at: t(2))
        let report = try await pass(new, at: 3)
        XCTAssertEqual(report.missing, [zone])
        XCTAssertEqual(server.shown(in: zone), [name("p", zone), "hello"])
        let copy = try await new.copy()
        let now = try await new.writer.unconfirmed(in: zone, lastRead: server.records(zone)!, library: XCTUnwrap(copy))
        XCTAssertEqual(now.notRemoved.count, 3)
        try await new.writer.stop(zone)
        try await pass(new, at: 3)
        XCTAssertEqual(server.names, [])
    }

    /// The zone was made, but the answer got lost, and the phone stops it.
    func testAStoppedZoneIsNotMadeAgainAfterALostAnswer() async throws {
        put(mac, R.trip("A", at: t(0)), R.photo("p", trip: "A", at: t(0)))
        mac.fault = .lostAnswer
        let zone = try await mac.writer.start(chapterID: "A", name: "Trip", photoIDs: ["p"], at: t(1))
        try await pass(mac, at: 1)
        XCTAssertEqual(server.names, [zone])
        try await phone.writer.stop(zone)
        try await pass(phone, at: 2)
        mac.fault = .none
        let report = try await pass(mac, at: 3)
        XCTAssertEqual(report.gone, [zone])
        XCTAssertEqual(server.names, [])
    }

    func testAChapterTheOwnZoneDoesNotHaveIsNotSharedYet() async throws {
        mac.sendsOwnZone = false
        put(mac, R.trip("A", at: t(0)), R.photo("p", trip: "A", at: t(0)))
        _ = try await mac.writer.start(chapterID: "A", name: "Trip", photoIDs: ["p"], at: t(1))
        try await pass(mac, at: 1)
        XCTAssertEqual(server.names, [])
        mac.sendsOwnZone = true
        try await pass(mac, at: 2)
        XCTAssertEqual(server.names.count, 1)
    }

    func testRenamingAndOff() async throws {
        let zone = try await share()
        try await phone.writer.rename(zone, to: "New")
        try await pass(phone, at: 2)
        try await pass(mac, at: 3)
        XCTAssertEqual(server.records(zone)?.first { $0.type == .trip }?.fields["name"], .string("New"))
        let off = ChapterShareWriter(accountFolder: mac.folder, cloud: mac, library: mac, isEnabled: { false })
        do { _ = try await off.pass(); XCTFail("off") } catch { XCTAssertEqual(error as? ChapterShareWriter.Failure, .off) }
        XCTAssertFalse(ChapterFriendsFlag.isEnabled(in: UserDefaults(suiteName: UUID().uuidString)!))
    }
}
