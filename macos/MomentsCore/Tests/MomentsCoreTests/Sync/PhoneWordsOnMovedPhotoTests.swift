import Foundation
import XCTest
@testable import MomentsCore

/// A Mac moves this person's photo to a private chapter. Their phone can
/// learn of it from the own zone while the shared zone still holds the photo
/// in its old chapter. Words written on the phone in between stay with this
/// person. All records are synthetic.
final class PhoneWordsOnMovedPhotoTests: XCTestCase {
    private typealias F = SyncFixtures
    private typealias P = PhoneRuleFixtures

    // MARK: Four devices, from the Mac's move to both people's devices

    private struct Couple {
        let sharedZone = InMemorySyncServer()
        let mac: ModelDevice
        let phone: ModelDevice
        let othersMac: ModelDevice
        let othersPhone: ModelDevice

        /// The photo "photo" is this person's, in the shared chapter "open".
        /// `inviter` false: this person was invited, so the chapter and its
        /// sharing are the other person's.
        init(inviter: Bool) throws {
            let mine = InMemorySyncServer(), others = InMemorySyncServer()
            let photo = F.media("photo", trip: "open"), secret = F.trip("secret")
            let words = F.memory("old-words", media: "photo", text: "shared words")
            mac = try ModelDevice(kind: .mac, isOwner: inviter, sharedZone: sharedZone, ownZone: mine,
                                  records: inviter ? [F.trip("open"), secret, photo, words] : [secret])
            phone = try ModelDevice(kind: .phone, isOwner: inviter, sharedZone: sharedZone, ownZone: mine)
            othersMac = try ModelDevice(kind: .mac, isOwner: !inviter, sharedZone: sharedZone, ownZone: others,
                                        records: inviter ? [] : [F.trip("open"), F.media("theirs", trip: "open")])
            othersPhone = try ModelDevice(kind: .phone, isOwner: !inviter, sharedZone: sharedZone, ownZone: others)
            (inviter ? mac : othersMac).sharedTrips = ["open"]
            settle()
            if !inviter {
                mac.macEdit(photo)
                mac.macEdit(words)
                settle()
            }
        }

        func settle() {
            for _ in 0..<4 {
                mac.macSync()
                othersMac.macSync()
                for phone in [phone, othersPhone] {
                    phone.phoneSync()
                    phone.phoneCatchUp()
                    phone.phoneSync()
                }
            }
        }

        func movePhoto(to trip: String, at seconds: Double) {
            var photo = mac.local.record(for: SyncRecordKey(.mediaItem, "photo"))!
            photo["tripID"] = .reference(trip)
            photo["updatedAt"] = .date(F.at(seconds))
            mac.macEdit(photo)
        }

        func shares(_ type: SyncRecordType, _ id: String) -> Bool {
            sharedZone.record(type: type, recordName: SyncRecordName.make(type: type, id: id)) != nil
        }

        var sharedTexts: [String] {
            sharedZone.records(of: .memory).compactMap { $0["text"]?.stringValue }
        }
    }

    private func checkWordsStayPrivateUntilThePhotoIsSharedAgain(inviter: Bool) throws {
        let couple = try Couple(inviter: inviter)
        XCTAssertTrue(couple.shares(.mediaItem, "photo"))
        XCTAssertEqual(couple.othersPhone.text(of: "old-words"), "shared words")

        // The Mac's own zone is up to date; its shared zone is not yet.
        couple.movePhoto(to: "secret", at: 100)
        couple.mac.syncOwnZone()
        couple.phone.phoneSync()
        couple.phone.phoneCatchUp()
        XCTAssertEqual(couple.phone.local.record(for: SyncRecordKey(.mediaItem, "photo"))?.string("tripID"), "secret")
        XCTAssertTrue(couple.phone.shared.coordinator.isInZone(SyncRecordKey(.mediaItem, "photo")))

        var edited = try XCTUnwrap(couple.phone.local.record(for: SyncRecordKey(.memory, "old-words")))
        edited["text"] = .string("private edit")
        edited["updatedAt"] = .date(F.at(110))
        couple.phone.phoneWrite(edited)
        couple.phone.phoneWrite(F.memory("new-words", media: "photo", text: "private words", at: 111))
        couple.phone.phoneWrite(F.comment("reply", memory: "new-words", text: "private reply", at: 112))
        couple.phone.phoneSync()
        couple.phone.phoneCatchUp()
        couple.phone.phoneSync()
        XCTAssertEqual(couple.sharedTexts, ["shared words"])
        XCTAssertFalse(couple.shares(.comment, "reply"))

        // The Mac takes the photo out; the words are on both own devices.
        couple.settle()
        XCTAssertFalse(couple.shares(.mediaItem, "photo"))
        XCTAssertEqual(couple.sharedTexts, [])
        for device in [couple.mac, couple.phone] {
            XCTAssertEqual(device.text(of: "old-words"), "private edit")
            XCTAssertEqual(device.text(of: "new-words"), "private words")
            XCTAssertTrue(device.has(.comment, "reply"))
        }
        for device in [couple.othersMac, couple.othersPhone] {
            XCTAssertNil(device.text(of: "new-words"))
            XCTAssertNotEqual(device.text(of: "old-words"), "private edit")
        }

        // Shared again by hand: everything reaches the other person.
        couple.movePhoto(to: "open", at: 200)
        couple.settle()
        for device in [couple.othersMac, couple.othersPhone] {
            XCTAssertEqual(device.text(of: "old-words"), "private edit")
            XCTAssertEqual(device.text(of: "new-words"), "private words")
            XCTAssertTrue(device.has(.comment, "reply"))
        }
    }

    /// Saving on the iPhone without sending to Daily still syncs the words:
    /// in a shared chapter the other person reads them, in a private one they
    /// do not. What the page calls it (`WordsAudience`) must agree.
    func testWordsSavedWithoutSendingReachTheOtherPersonOnlyInASharedChapter() throws {
        for inviter in [true, false] {
            for (chapter, reaches) in [("open", true), ("secret", false)] {
                let couple = try Couple(inviter: inviter)
                if chapter == "secret" { couple.movePhoto(to: chapter, at: 100) }
                couple.settle()
                couple.phone.phoneWrite(F.memory("saved-only", media: "photo", text: "saved, not sent", at: 110))
                couple.settle()
                for device in [couple.othersMac, couple.othersPhone] {
                    XCTAssertEqual(device.text(of: "saved-only") != nil, reaches, "inviter \(inviter), \(chapter)")
                }
                let audience = WordsAudience.resolve(
                    account: .signedIn, sharing: .joined, isShareStateSettled: true,
                    sharedChapterIDs: ["open"], zoneChapterIDs: ["open"], chapterID: chapter
                )
                XCTAssertEqual(audience, reaches ? .bothOfUs : .onlyMe)
            }
        }
    }

    /// The inviter stops sharing a chapter that also holds the invited
    /// person's photo. Until that person's Mac takes the photo out, words
    /// written on it on the inviter's phone still reach them.
    func testWordsOnTheOtherPersonsPhotoInAChapterNoLongerSharedAreNotPrivate() throws {
        let zone = InMemorySyncServer(), mine = InMemorySyncServer(), others = InMemorySyncServer()
        let mac = try ModelDevice(kind: .mac, isOwner: true, sharedZone: zone, ownZone: mine, records: [F.trip("open"), F.trip("other")])
        let phone = try ModelDevice(kind: .phone, isOwner: true, sharedZone: zone, ownZone: mine)
        let othersMac = try ModelDevice(kind: .mac, isOwner: false, sharedZone: zone, ownZone: others)
        let othersPhone = try ModelDevice(kind: .phone, isOwner: false, sharedZone: zone, ownZone: others)
        mac.sharedTrips = ["open", "other"]
        mac.macSync()
        othersMac.macSync()
        othersMac.macEdit(F.media("theirs", trip: "open"))
        othersMac.macSync()
        mac.macSync()
        mac.sharedTrips = ["other"]
        mac.macSync()
        phone.phoneSync()
        XCTAssertFalse(phone.shared.coordinator.isInZone(SyncRecordKey(.trip, "open")))
        XCTAssertTrue(phone.has(.mediaItem, "theirs"))

        phone.phoneWrite(F.memory("words", media: "theirs", text: "saved, not sent", at: 300))
        phone.phoneSync()
        othersPhone.phoneSync()
        XCTAssertEqual(othersPhone.text(of: "words"), "saved, not sent")
        XCTAssertEqual(WordsAudience.resolve(
            account: .signedIn, sharing: .joined, isShareStateSettled: true, sharedChapterIDs: ["other"],
            zoneChapterIDs: ["other"], chapterID: "open", isOnOtherPersonsPhoto: true
        ), .bothOfUs)
    }

    /// The invited person joined on their Mac; their phone has not read the
    /// share. Their photo names a chapter the phone does not have, and words
    /// written on it there reach the inviter through the own zone and the Mac.
    func testWordsOnAPhotoInAChapterThePhoneDoesNotHaveReachTheInviter() throws {
        let couple = try Couple(inviter: false)
        let phone = try ModelDevice(kind: .phone, isOwner: false, sharedZone: InMemorySyncServer(), ownZone: couple.mac.own.driver.server)
        phone.fetch(phone.own)
        XCTAssertEqual(phone.local.record(for: SyncRecordKey(.mediaItem, "photo"))?.string("tripID"), "open")
        XCTAssertFalse(phone.has(.trip, "open"))
        phone.phoneWrite(F.memory("words", media: "photo", text: "saved, not sent", at: 400))
        phone.own.driver.send()
        couple.settle()
        XCTAssertEqual(couple.othersPhone.text(of: "words"), "saved, not sent")
        XCTAssertEqual(WordsAudience.resolve(
            account: .signedIn, sharing: .none, isShareStateSettled: true, sharedChapterIDs: [],
            zoneChapterIDs: [], chapterID: "open", isPhotoUnplaced: true, isChapterMissing: true
        ), .unsure)
    }

    func testTheInvitersPhoneKeepsWordsOnAPhotoTheirMacMadePrivate() throws {
        try checkWordsStayPrivateUntilThePhotoIsSharedAgain(inviter: true)
    }

    func testTheInvitedPersonsPhoneKeepsWordsOnAPhotoTheirMacMadePrivate() throws {
        try checkWordsStayPrivateUntilThePhotoIsSharedAgain(inviter: false)
    }

    /// Moved away and back before the shared zone ever lost the photo.
    func testWordsGoOutWhenThePhotoComesBackBeforeTheSharedZoneNoticed() throws {
        let couple = try Couple(inviter: true)
        couple.movePhoto(to: "secret", at: 100)
        couple.mac.syncOwnZone()
        couple.phone.phoneSync()
        couple.phone.phoneWrite(F.memory("new-words", media: "photo", text: "for later", at: 110))
        couple.phone.phoneSync()
        XCTAssertFalse(couple.shares(.memory, "new-words"))
        couple.movePhoto(to: "open", at: 120)
        couple.settle()
        XCTAssertEqual(couple.othersPhone.text(of: "new-words"), "for later")
    }

    /// The inviter stops sharing a chapter that also holds the invited
    /// person's photo. That photo waits in the shared zone for its owner's
    /// Mac, but the phone has already seen the chapter leave.
    func testWordsStayOnceThePhotosChapterLeftTheZone() throws {
        let couple = try Couple(inviter: false)
        couple.othersMac.macEdit(F.trip("other"))
        couple.othersMac.sharedTrips = ["other"]
        couple.othersMac.macSync()
        couple.phone.phoneSync()
        let zone = couple.phone.shared.coordinator
        XCTAssertFalse(zone.isInZone(SyncRecordKey(.trip, "open")))
        XCTAssertTrue(zone.isInZone(SyncRecordKey(.mediaItem, "photo")))

        couple.phone.phoneWrite(F.memory("new-words", media: "photo", text: "after unshare", at: 300))
        couple.phone.phoneSync()
        couple.phone.phoneCatchUp()
        couple.phone.phoneSync()
        XCTAssertFalse(couple.shares(.memory, "new-words"))
        couple.settle()
        XCTAssertEqual(couple.mac.text(of: "new-words"), "after unshare")
        XCTAssertNil(couple.othersMac.text(of: "new-words"))
        XCTAssertNil(couple.othersPhone.text(of: "new-words"))
    }

    // MARK: One phone and the shared zone

    /// The phone's shared zone, on disk so that it can be opened again.
    private final class Phone {
        let server = InMemorySyncServer()
        let folder = F.temporaryFolder()
        let local: InMemorySyncLocalStore
        private(set) var writer: PhoneSyncWriter!
        private(set) var driver: InMemorySyncDriver!

        init(_ rows: [SyncRecord]) throws {
            local = InMemorySyncLocalStore(rows)
            for row in rows where row.id != "secret" {
                _ = server.save(SyncPhoneWire.accounts.toWire(row).withID, recordName: SyncRecordName.make(type: row.type, id: SyncPhoneWire.accounts.toWire(row).id), systemFields: nil)
            }
            try open()
            driver.fetch()
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func open() throws {
            let sync = SyncCoordinator(accounts: SyncPhoneWire.accounts, state: try SyncStateStore(folder: folder), database: .privateDatabase, local: local)
            writer = PhoneSyncWriter(coordinator: sync, zone: .shared, coupleRitualsEnabled: true, voiceMemoriesEnabled: true)
            driver = InMemorySyncDriver(coordinator: sync, server: server)
        }

        /// As a fetch of the own zone leaves it: in the library, not
        /// reported as this phone's edit.
        func move(_ photo: String, to trip: String?, at seconds: Double = 100) {
            var record = local.record(for: SyncRecordKey(.mediaItem, photo))!
            record["tripID"] = trip.map { .reference($0) }
            record["updatedAt"] = .date(F.at(seconds))
            local.write(record)
        }

        func write(_ records: [SyncRecord]) {
            for record in records { local.write(record) }
            writer.saved(Set(records.map(\.key)), deleted: [])
        }

        func waiting(_ record: SyncRecord) -> Bool { writer.coordinator.pending.hasPendingSave(record.key) }
    }

    private enum SyncPhoneWire {
        static let accounts = SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount)
    }

    private static let zoneRows: [SyncRecord] = [
        F.trip("open"), F.trip("other-open"), F.trip("secret"),
        F.place("city", name: "Synthetic City"), F.place("spot", name: "Synthetic Spot", parent: "city"),
        F.media("photo", trip: "open", place: "spot", day: "2023-11-14"),
        F.media("stays", trip: "open", place: "city", day: "2023-11-15"),
        F.memory("mem", media: "photo", text: "shared words"),
        F.memory("theirs", media: "photo", text: "their words", author: F.partnerAccount),
        P.photoNote("note", media: "photo")
    ]

    private static func capsule(_ id: String, media: String) -> SyncRecord {
        SyncRecord(type: .timeCapsule, id: id, fields: [
            "mediaID": .reference(media), "authorAccountID": .string(SyncAccountMap.localAlias),
            "text": .string("synthetic letter"), "createdAt": .date(F.t0), "updatedAt": .date(F.t0)
        ])
    }

    private static func voice(_ id: String, media: String) -> SyncRecord {
        SyncRecord(type: .voiceMemory, id: id, fields: [
            "mediaID": .reference(media), "authorAccountID": .string(SyncAccountMap.localAlias),
            "transcript": .string("synthetic voice"), "createdAt": .date(F.t0), "updatedAt": .date(F.t0)
        ])
    }

    private static func stamp(on memory: String) -> SyncRecord {
        SyncRecord(type: .memoryStamp, id: "\(memory):\(SyncAccountMap.localAlias)", fields: [
            "memoryID": .reference(memory), "accountID": .string(SyncAccountMap.localAlias), "updatedAt": .date(F.t0)
        ])
    }

    /// Every kind of words that reaches the zone only through "photo".
    private static let wordsOnPhoto: [SyncRecord] = [
        F.memory("new", media: "photo", text: "private"),
        F.memory("mem", media: "photo", text: "edited", at: 50),
        F.comment("on-new", memory: "new", text: "private"),
        F.comment("on-mine", memory: "mem", text: "private"),
        F.comment("on-theirs", memory: "theirs", text: "private"),
        P.revision("rev", of: "mem", by: SyncAccountMap.localAlias),
        F.favorite(media: "photo", on: true),
        P.placeName(media: "photo", place: "spot"),
        P.placeName(media: nil, place: "spot"),
        P.photoNote("new-note", media: "photo"),
        P.placeNote("on-spot", placeKey: "synthetic spot"),
        P.placeNote("from-note", placeKey: "made up", source: "note"),
        P.collectionMemory("event", scope: "event", key: "e", source: "note"),
        P.dayNote("day", day: "2023-11-14", trip: "open"),
        voice("voice", media: "photo"), capsule("capsule", media: "photo"),
        stamp(on: "mem"), stamp(on: "theirs")
    ]

    func testEveryKindOfWordsFollowsThePhotosChapter() throws {
        for destination in ["open", "other-open", "secret", nil] as [String?] {
            let phone = try Phone(Self.zoneRows)
            phone.move("photo", to: destination)
            phone.write(Self.wordsOnPhoto)
            let shared = destination?.hasSuffix("open") ?? false
            for record in Self.wordsOnPhoto {
                XCTAssertEqual(phone.waiting(record), shared, "\(record.type) \(record.id), photo in \(destination ?? "no chapter")")
            }
        }
    }

    func testWordsOnWhatStaysSharedStillGo() throws {
        let phone = try Phone(Self.zoneRows)
        phone.move("photo", to: "secret")
        let words: [SyncRecord] = [
            F.memory("fine", media: "stays", text: "shared"), P.dayNote("day2", day: "2023-11-15", trip: "open"),
            P.placeNote("on-city", placeKey: "synthetic city"), P.placeName(media: nil, place: "city"),
            P.chapterNote("chapter", trip: "open")
        ]
        phone.write(words)
        for record in words { XCTAssertTrue(phone.waiting(record), "\(record.type) \(record.id)") }
    }

    /// Queued offline while shared, then the move arrives, also across a
    /// relaunch: the queue is checked again as it leaves.
    func testWordsAlreadyQueuedStayWhenTheMoveArrivesFirst() throws {
        for relaunch in [false, true] {
            let phone = try Phone(Self.zoneRows)
            phone.server.isReachable = false
            let words = F.memory("queued", media: "photo", text: "written offline", at: 60)
            phone.write([words])
            XCTAssertTrue(phone.waiting(words))
            phone.move("photo", to: "secret")
            try phone.writer.coordinator.flush(force: true)
            if relaunch { try phone.open() }
            phone.server.isReachable = true
            phone.driver.send()
            phone.writer.catchUp(localRecords: Array(phone.local.records.values))
            phone.driver.send()
            XCTAssertEqual(phone.server.records(of: .memory).count, 2, "relaunch \(relaunch)")
            XCTAssertEqual(phone.local.record(for: words.key)?.string("text"), "written offline")

            // Back in a shared chapter: the next catch-up sends them.
            phone.move("photo", to: "open", at: 200)
            phone.writer.catchUp(localRecords: Array(phone.local.records.values))
            phone.driver.send()
            XCTAssertEqual(phone.server.records(of: .memory).count, 3)
        }
    }

    /// A Mac takes the photo and the words on it out in several steps.
    func testAnEditStaysWhenThePhotoLeftTheZoneBeforeItsWords() throws {
        let phone = try Phone(Self.zoneRows)
        phone.move("photo", to: "secret")
        phone.writer.coordinator.state.removeBase(SyncRecordKey(.mediaItem, "photo"))
        let edit = F.memory("mem", media: "photo", text: "private", at: 120)
        phone.write([edit])
        XCTAssertFalse(phone.waiting(edit))
    }

    /// Taking one's own words out of the share is always allowed.
    func testDeletingOwnWordsOnAMovedPhotoStillReachesTheZone() throws {
        let phone = try Phone(Self.zoneRows)
        phone.move("photo", to: "secret")
        let key = SyncRecordKey(.memory, "mem")
        phone.local.remove(key)
        phone.writer.saved([], deleted: [key])
        phone.driver.send()
        XCTAssertEqual(phone.server.records(of: .memory).count, 1)
    }

    /// The other person's photo is shared by them: only the zone says where
    /// it is.
    func testWordsOnTheOtherPersonsPhotoGoByTheZone() throws {
        var theirs = F.media("their-photo", trip: "open")
        theirs["ownerAccountID"] = .string(F.partnerAccount)
        let phone = try Phone(Self.zoneRows + [theirs])
        phone.move("their-photo", to: "secret")
        let words = F.memory("fine", media: "their-photo", text: "shared")
        phone.write([words])
        XCTAssertTrue(phone.waiting(words))
    }

    /// Moved into a chapter this person has just stopped sharing, which the
    /// zone still holds.
    func testAChapterBeingUnsharedIsNoSharedDestination() throws {
        let server = InMemorySyncServer(), folder = F.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rows = [F.trip("open"), F.trip("leaving"), F.media("photo", trip: "open")]
        let local = InMemorySyncLocalStore(rows)
        let sync = SyncCoordinator(accounts: SyncPhoneWire.accounts, state: try SyncStateStore(folder: folder), database: .privateDatabase, local: local)
        let writer = PhoneSyncWriter(coordinator: sync, zone: .shared,
                                     libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: ["open", "leaving"]))
        let driver = InMemorySyncDriver(coordinator: sync, server: server)
        writer.saved(Set(rows.map(\.key)), deleted: [])
        driver.sync()
        server.isReachable = false
        writer.ownerRemovalScope = { .init(epoch: 1, ids: ["leaving"]) }
        writer.refreshRemovals()
        var moved = rows[2]
        moved["tripID"] = .reference("leaving")
        moved["updatedAt"] = .date(F.at(100))
        local.write(moved)
        let words = F.memory("words", media: "photo", text: "private", at: 110)
        local.write(words)
        XCTAssertFalse(writer.rule.maySend(words, in: sync))
    }
}

private extension SyncRecord {
    /// As a device writes it to a zone.
    var withID: SyncRecord {
        var copy = self
        copy.fields[SyncSchema.idField] = .string(id)
        return copy
    }
}
