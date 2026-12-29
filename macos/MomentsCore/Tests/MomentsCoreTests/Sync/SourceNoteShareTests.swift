import Foundation
import XCTest
@testable import MomentsCore

/// A text about a day, a place or a chapter that was made from a photo note
/// goes to the partner only when that note's photo is shared, whatever else
/// is shared of the day or the place. The same on the Mac and the iPhone, for
/// both people, with everything the partner could read looked at after every
/// sync.
final class SourceNoteShareTests: XCTestCase {
    private typealias F = SyncFixtures
    private typealias R = PhoneRuleFixtures
    private static let day = "2023-11-14"

    /// One person's Mac and iPhone, and the partner's Mac. `writer` is the
    /// owner of the share or the invited person.
    private final class World: CustomStringConvertible {
        let zone = InMemorySyncServer(), ownZone = InMemorySyncServer()
        private(set) var mac: ModelDevice
        let phone: ModelDevice, partner: ModelDevice, invited: Bool
        /// Every text that was in the shared zone at some time.
        private(set) var seen = Set<String>()

        /// "shared" and "beside" are in the shared trip, "private" is not,
        /// "moving" starts outside; all are of one day and one place.
        init(invited: Bool) throws {
            self.invited = invited
            let trip: [SyncRecord] = [F.trip("t1"), F.place("spot", name: "Spot")]
            func photo(_ id: String, _ trip: String) -> SyncRecord { F.media(id, trip: trip, place: "spot", day: SourceNoteShareTests.day) }
            let mine: [SyncRecord] = [F.trip("t2"), photo("private", "t2"), photo("moving", "t2")]
            mac = try ModelDevice(kind: .mac, isOwner: !invited, sharedZone: zone, ownZone: ownZone, records: invited ? mine : trip + mine, hasSharingList: true)
            phone = try ModelDevice(kind: .phone, isOwner: !invited, sharedZone: zone, ownZone: ownZone, hasSharingList: true)
            partner = try ModelDevice(kind: .mac, isOwner: invited, sharedZone: zone, ownZone: InMemorySyncServer(), records: invited ? trip : [])
            for device in [mac, phone, partner] { Self.join(device) }
            (invited ? partner : mac).sharedTrips = ["t1"]
            (invited ? partner : mac).macEdit(photo("beside", "t1"))
            sync()
            mac.macEdit(photo("shared", "t1"))
            sync()
        }

        /// The Mac's library comes back from `backup`, and what only the lost
        /// one knew of the zones is gone.
        func restoreMac(_ backup: [SyncRecord], at seconds: Double) throws {
            let trips = mac.sharedTrips
            mac = try ModelDevice(
                kind: .mac, isOwner: !invited, sharedZone: zone, ownZone: ownZone, records: backup, restoredAt: SyncFixtures.at(seconds), hasSharingList: true
            )
            Self.join(mac)
            mac.sharedTrips = trips
        }

        /// A device's two zones know each other, as in the app.
        static func join(_ device: ModelDevice) {
            let own: SyncCoordinator = device.own.coordinator
            SyncCoordinator.join(shared: device.shared.coordinator, own: own)
            device.shared.coordinator.ownZoneVersion = { [weak own] in own?.state.base(for: $0) }
        }

        var description: String { invited ? "invited person" : "owner" }

        func sync(_ devices: [ModelDevice]? = nil, times: Int = 3) {
            for _ in 0..<times {
                for device in devices ?? [mac, phone, partner] {
                    if device.kind == .mac { device.macSync() } else {
                        device.phoneSync()
                        device.phoneCatchUp()
                        device.links.forEach { $0.driver.send() }
                    }
                    seen.formUnion(shown)
                }
            }
        }

        /// First saves into the own zone that landed, unknown to the device.
        func loseAnswers(_ device: ModelDevice) {
            // Until the own zone has the list of shared trips, nothing goes there.
            guard invited || device.ownZoneHasSharingList else { return }
            for row in device.local.records.values where row.type == .collectionMemory && !device.own.coordinator.isInZone(row.key) {
                let name = SyncRecordName.make(type: row.type, id: row.id)
                guard device.own.coordinator.accounts.canEdit(row), ownZone.record(type: row.type, recordName: name) == nil else { continue }
                _ = ownZone.save(device.own.coordinator.accounts.toWire(row), recordName: name, systemFields: nil)
            }
        }

        func look() { seen.formUnion(shown) }

        /// Every text in the shared zone now.
        var shown: Set<String> {
            Set(SyncRecordType.allCases.flatMap { zone.records(of: $0) }.compactMap { $0.string("text") })
        }

        func write(_ row: SyncRecord, _ text: String, on device: ModelDevice, at seconds: Double) {
            var row = row
            row["text"] = .string(text)
            row["updatedAt"] = .date(F.at(seconds))
            if device.kind == .mac { device.macEdit(row) } else { device.phoneWrite(row) }
        }

        /// Everything as 1.2.2 left it: no text names where it was written.
        func forgetSources() {
            for server in [zone, ownZone] {
                for type in [SyncRecordType.collectionMemory, .placeNote] {
                    for record in server.records(of: type) {
                        let name = SyncRecordName.make(type: type, id: record.id)
                        _ = server.save(Self.bare(record), recordName: name, systemFields: server.read(name)?.fields)
                    }
                }
            }
            for device in [mac, phone, partner] {
                for record in device.local.records.values where record.string("sourceNoteID") != nil { device.local.write(Self.bare(record)) }
            }
            sync()
        }

        private static func bare(_ record: SyncRecord) -> SyncRecord {
            var bare = record
            bare.fields["sourceNoteID"] = nil
            return bare
        }

        func move(_ photo: String, to trip: String, at seconds: Double) {
            var row = mac.local.record(for: SyncRecordKey(.mediaItem, photo))!
            row["tripID"] = .reference(trip)
            row["updatedAt"] = .date(F.at(seconds))
            mac.macEdit(row)
        }
    }

    /// Each kind of text that can come from a note.
    private static func texts(_ id: String, from source: String?) -> [SyncRecord] {
        [
            R.collectionMemory("day-" + id, scope: "day", key: day, source: source),
            R.collectionMemory("trip-" + id, scope: "trip", key: "t1", source: source),
            R.placeNote("place-" + id, placeKey: "spot", source: source)
        ]
    }

    /// `row` after its chapter became part of `trip`, or was deleted (nil), as
    /// `TripEdits` does it.
    private static func moved(_ row: SyncRecord, from old: String = "t1", to trip: String?) -> SyncRecord {
        var moved = row
        moved.setReference("sourceNoteID", SourceNotes.moved(row.string("sourceNoteID"), from: old, to: trip))
        return moved
    }

    /// An earlier version of `text`, as a conflict keeps it.
    private static func earlierVersion(_ id: String, of text: SyncRecord) -> SyncRecord {
        R.revision(id, of: text.id, by: SyncAccountMap.localAlias, type: text.type, source: text.string("sourceNoteID"))
    }

    /// Runs `body` for both people, writing on the Mac and on the iPhone.
    private func everywhere(_ body: (World, ModelDevice, String) throws -> Void) throws {
        for invited in [false, true] {
            for onPhone in [false, true] {
                let world = try World(invited: invited)
                try body(world, onPhone ? world.phone : world.mac, "\(world), \(onPhone ? "iPhone" : "Mac")")
            }
        }
    }

    func testOnlyATextFromASharedPhotoGoes() throws {
        try everywhere { world, device, name in
            for photo in ["private", "shared"] {
                world.write(R.photoNote("note-" + photo, media: photo), photo + " note", on: device, at: 10)
                for row in Self.texts(photo, from: "note-" + photo) {
                    world.write(row, photo + " " + row.id, on: device, at: 11)
                    let revision = Self.earlierVersion("earlier-" + row.id, of: row)
                    world.write(revision, photo + " earlier " + row.id, on: device, at: 11)
                }
            }
            for row in Self.texts("typed", from: nil) { world.write(row, "typed " + row.id, on: device, at: 12) }
            world.sync()
            XCTAssertEqual(world.seen.filter { $0.hasPrefix("private") }, [], name)
            XCTAssertEqual(world.seen.filter { $0.hasPrefix("shared") }.count, 7, "\(name): the note, three texts, their earlier versions")
            XCTAssertEqual(world.seen.filter { $0.hasPrefix("typed") }.sorted(), ["typed place-typed", "typed trip-typed"], "\(name): without a source, words about a day wait")
            // A line about the other person's trip has only the shared zone to
            // travel through (``OwnZoneScope``): held, it stays where it was written.
            for row in Self.texts("private", from: nil) where !(world.invited && row.id.hasPrefix("trip")) {
                XCTAssertTrue(world.mac.has(row.type, row.id) && world.phone.has(row.type, row.id), "\(name): on the person's own devices")
            }
        }
    }

    /// What 1.2.2 wrote about a day, on the page of a chapter that is not
    /// shared: a shared photo of the same day must not take it along.
    func testTypedWordsThatNameNoChapterStayWithTheWriter() throws {
        try everywhere { world, device, name in
            let line = R.collectionMemory("line", scope: "day", key: Self.day)
            world.write(line, "secret", on: device, at: 10)
            world.sync()
            world.write(line, "secret, edited", on: device, at: 11)
            world.sync()
            XCTAssertEqual(world.seen.filter { $0.hasPrefix("secret") }, [], name)
            for own in [world.mac, world.phone] { XCTAssertEqual(own.local.record(for: line.key)?.string("text"), "secret, edited", name) }
        }
    }

    /// Words about a day go where the chapter they were typed in goes.
    func testTypedWordsFollowTheirChapters() throws {
        try everywhere { world, device, name in
            func line(_ id: String, _ trips: [String]) -> SyncRecord {
                R.collectionMemory(id, scope: "day", key: Self.day, source: SourceNotes.chapters(trips))
            }
            world.write(line("a", ["t1"]), "open", on: device, at: 10)
            world.write(line("b", ["t2"]), "secret", on: device, at: 10)
            world.write(line("c", ["t1", "t2"]), "secret or not", on: device, at: 10)
            world.write(line("d", []), "secret, no chapter", on: device, at: 10)
            world.sync()
            XCTAssertTrue(world.shown.contains("open"), name)
            XCTAssertEqual(world.seen.filter { $0.hasPrefix("secret") }, [], name)
            world.write(line("a", ["t1"]), "open, edited", on: device === world.mac ? world.phone : world.mac, at: 11)
            world.sync()
            XCTAssertTrue(world.partner.local.record(for: line("a", []).key)?.string("text") == "open, edited", name)

            // Its chapter is deleted; the day still has shared photos.
            var gone = line("a", ["t1"])
            gone["sourceNoteID"] = .reference(SourceNotes.moved(gone.string("sourceNoteID"), from: "t1", to: nil)!)
            world.write(gone, "open, edited", on: world.mac, at: 12)
            world.sync()
            XCTAssertFalse(world.shown.contains("open, edited"), name)
            XCTAssertFalse(world.partner.has(.collectionMemory, "a"), name)
            for own in [world.mac, world.phone] { XCTAssertTrue(own.has(.collectionMemory, "a"), name) }
            gone.setReference("sourceNoteID", SourceNotes.restored(line("a", ["t1"]).string("sourceNoteID"), over: gone.string("sourceNoteID")))
            world.write(gone, "open, edited", on: world.mac, at: 13)
            world.sync()
            XCTAssertTrue(world.shown.contains("open, edited"), "\(name): the delete undone")

            // The invited person's Mac does not choose what is shared.
            guard !world.invited else { return }
            world.mac.sharedTrips = ["t1", "t2"]
            world.sync()
            XCTAssertEqual(world.shown.filter { $0.hasPrefix("secret") }.sorted(), ["secret", "secret or not"], name)
            // Its own chapter leaves; the day still has shared photos.
            world.mac.sharedTrips = ["t2"]
            world.sync()
            XCTAssertFalse(world.shown.contains("open, edited"), name)
            XCTAssertFalse(world.partner.has(.collectionMemory, "a"), name)
            XCTAssertTrue(world.shown.isSuperset(of: ["secret", "secret or not"]), "\(name): what the partner has of both stays")
            for own in [world.mac, world.phone] { XCTAssertEqual(own.local.record(for: line("a", []).key)?.string("text"), "open, edited", name) }
        }
    }

    /// A chapter's page shows every own line of the day, also one typed in
    /// another chapter, and a tap changes it there.
    func testWordsAddedOnAnotherChaptersPageWaitForBoth() throws {
        try everywhere { world, device, name in
            let line = R.dayNote("line", day: Self.day, trip: "t1")
            world.write(line, "open", on: device, at: 10)
            world.sync()
            var edited = line
            edited["sourceNoteID"] = SourceNotes.rewritten(line.string("sourceNoteID"), inChapter: "t2").map { .reference($0) }
            world.write(edited, "open, secret", on: device, at: 11)
            let revision = Self.earlierVersion("earlier", of: edited)
            world.write(revision, "earlier secret", on: device, at: 11)
            world.sync()
            // Later on the shared chapter's own page: the secret is still in it.
            edited["sourceNoteID"] = SourceNotes.rewritten(edited.string("sourceNoteID"), inChapter: "t1").map { .reference($0) }
            world.write(edited, "open, secret, more", on: device === world.mac ? world.phone : world.mac, at: 12)
            world.sync()
            XCTAssertEqual(world.seen.filter { $0.contains("secret") }, [], name)
            XCTAssertEqual(world.partner.local.record(for: line.key)?.string("text"), "open", "\(name): the partner keeps what they had")
            for own in [world.mac, world.phone] { XCTAssertEqual(own.local.record(for: line.key)?.string("text"), "open, secret, more", name) }
            guard !world.invited else { return }
            world.mac.sharedTrips = ["t1", "t2"]
            world.sync()
            XCTAssertEqual(world.partner.local.record(for: line.key)?.string("text"), "open, secret, more", name)
        }
        XCTAssertEqual(SourceNotes.rewritten("kept:trip:a", inChapter: "a"), "kept:trip:a")
        XCTAssertEqual(SourceNotes.rewritten("note", inChapter: "a"), "kept:note,trip:a", "no AI mark")
        XCTAssertEqual(SourceNotes.rewritten("kept:trip:a", inChapter: nil), "kept:trip:a,unknown")
        XCTAssertEqual(SourceNotes.rewritten(SourceNotes.unknown, inChapter: "a"), "kept:trip:a,unknown")
        XCTAssertNil(SourceNotes.rewritten(nil, inChapter: "a"), "still all chapters of the day")
    }

    /// Words added on a private chapter's page while the other device merged,
    /// split or deleted the line's chapter: whichever change is the later one.
    func testTwoChangesOfOneSourceKeepTheNewChapter() {
        func line(_ text: String, _ source: String?, at seconds: Double) -> SyncRecord {
            var line = R.collectionMemory("line", scope: "day", key: Self.day, source: source)
            line["text"] = .string(text)
            line["updatedAt"] = .date(F.at(seconds))
            return line
        }
        let base = line("open", "kept:trip:t1", at: 10)
        for seconds in [20.0, 40.0] {
            let edited = line("open, secret", "kept:trip:t1,trip:t2", at: seconds)
            for (moved, both) in [("t3", ["trip:t2", "trip:t3"]), (nil, ["deleted", "trip:t2"])].map({ (SourceNotes.moved("kept:trip:t1", from: "t1", to: $0), $1) }) {
                for (local, server) in [(edited, line("open", moved, at: 30)), (line("open", moved, at: 30), edited)] {
                    let merged = SyncMerger.merge(base: base, local: local, server: server).merged
                    XCTAssertEqual(merged.string("text"), "open, secret")
                    XCTAssertEqual(SourceNotes.ids(merged.string("sourceNoteID")), both)
                }
            }
        }
    }

    /// After a restore, words only the backup had: kept as an earlier version
    /// when the iPhone's later text merely has them somewhere inside. Text
    /// that goes on from them replaces them without a trace.
    func testShortWordsAreNotLostInsideOthers() throws {
        for (mine, later, isKept) in [("好", "今天不好", true), ("坏", "今天不好", true), ("今天", "今天不好", false)] {
            let world = try World(invited: false)
            world.write(R.dayNote("line", day: Self.day, trip: "t1"), "x", on: world.mac, at: 10)
            world.sync()
            var row = world.mac.local.record(for: SyncRecordKey(.collectionMemory, "line"))!
            row["text"] = .string(mine)
            row["updatedAt"] = .date(F.at(20))
            let backup = world.mac.local.records.values.filter { $0.key != row.key } + [row]
            world.write(world.phone.local.record(for: row.key)!, later, on: world.phone, at: 30)
            world.sync([world.phone])
            try world.restoreMac(backup, at: 40)
            world.sync()
            for device in [world.mac, world.phone] {
                XCTAssertEqual(device.local.record(for: row.key)?.string("text"), later)
                let earlier = device.local.records.values.filter { $0.type == .memoryRevision }.compactMap { $0.string("text") }
                XCTAssertEqual(earlier.contains(mine), isKept, "\(mine) before \(later) on the \(device.kind)")
            }
        }
    }

    /// One device has words from a private chapter's page in a line, the other
    /// changed the line without having them, and the first copy one of the
    /// zones shows to one of them is the other's. `through`: the zone that
    /// brought the line itself to the second device.
    func testAFirstCopyDoesNotDropAPrivateChapter() throws {
        for invited in [false, true] { for onPhone in [false, true] { for ownSent in [false, true] { for at in [20.0, 60.0] { for through in ["own", "shared"] {
            let world = try World(invited: invited)
            let writer = onPhone ? world.phone : world.mac, other = onPhone ? world.mac : world.phone
            let name = "\(world), private words on the \(onPhone ? "iPhone" : "Mac") at \(Int(at)), sent: \(ownSent), line through the \(through) zone"
            func sendOwn(_ device: ModelDevice) { if device.kind == .mac { device.syncOwnZone() } else { device.own.driver.send() } }
            func sendShared(_ device: ModelDevice) { if device.kind == .mac { device.syncSharedZone() } else { device.shared.driver.send() } }
            let line = R.dayNote("line", day: Self.day, trip: "t1")
            world.write(line, "open", on: writer, at: 10)
            sendOwn(writer)
            if through == "shared" { for _ in 0..<2 { sendShared(writer); writer.fetch(writer.own) } }
            other.fetch(through == "own" ? other.own : other.shared)
            XCTAssertTrue(other.has(.collectionMemory, "line"), name)
            var edited = line
            edited["sourceNoteID"] = SourceNotes.rewritten(line.string("sourceNoteID"), inChapter: "t2").map { .reference($0) }
            world.write(edited, "open, secret", on: writer, at: at)
            world.write(line, "open, more", on: other, at: 40)
            // Queued, and the own zone read since: only then does it go.
            sendShared(other)
            if through == "own" { other.fetch(other.own) }
            if ownSent { sendOwn(writer) }
            if through == "shared" { other.fetch(other.own) }
            sendShared(other)
            if through == "own" { XCTAssertTrue(world.shown.contains("open, more"), name) }
            writer.fetch(writer.shared)
            sendShared(writer)
            world.sync()
            XCTAssertEqual(world.seen.filter { $0.contains("secret") }, [], name)
            for own in [world.mac, world.phone] {
                let texts = own.local.records.values.filter { $0.id.hasPrefix("line") }.compactMap { $0.string("text") }
                XCTAssertTrue(texts.contains("open, secret"), "\(name): kept on the \(own.kind)")
                XCTAssertEqual(own.local.record(for: line.key)?.string("sourceNoteID"), "kept:trip:t1,trip:t2", name)
            }
        } } } } }
    }

    /// The own zone hears of a chapter's split before the shared zone does, so
    /// a phone that reads only the shared zone does not undo it.
    func testAPhoneThatReadsOnlyTheShareDoesNotUndoASplit() throws {
        for invited in [false, true] {
            let world = try World(invited: invited)
            if !invited { world.mac.macEdit(F.trip("t3")); world.mac.sharedTrips = ["t1", "t3"] }
            if invited { world.partner.macEdit(F.trip("t3")); world.partner.sharedTrips = ["t1", "t3"] }
            world.sync()
            let line = R.dayNote("line", day: Self.day, trip: "t1")
            world.write(line, "open", on: world.mac, at: 10)
            world.mac.syncOwnZone()
            world.phone.fetch(world.phone.own)
            world.write(Self.moved(line, to: "t3"), "open", on: world.mac, at: 50)
            world.sync([world.mac])
            XCTAssertTrue(world.shown.contains("open"), "\(world)")
            world.phone.fetch(world.phone.shared)
            world.phone.shared.driver.send()
            world.mac.macSync()
            world.sync()
            for device in [world.mac, world.phone, world.partner] {
                XCTAssertEqual(SourceNotes.trips(device.local.record(for: line.key)?.string("sourceNoteID")), ["t3"], "\(world), \(device.kind)")
            }
        }
    }

    /// Words written on a Mac restored from a backup, before it has read the
    /// zones again: the private chapter that the iPhone (`onMac` false) or
    /// that Mac itself named meanwhile stays, whichever zone comes first.
    func testWordsAfterARestoreKeepAPrivateChapter() throws {
        for invited in [false, true] { for ownFirst in [false, true] { for onMac in [false, true] {
            let world = try World(invited: invited)
            let name = "\(world), own zone first: \(ownFirst), private words on the \(onMac ? "Mac" : "iPhone")"
            let line = R.dayNote("line", day: Self.day, trip: "t1")
            world.write(line, "open", on: world.phone, at: 10)
            world.sync()
            let backup = Array(world.mac.local.records.values)
            try world.restoreMac(backup, at: 1_000)
            let mac = world.mac
            XCTAssertTrue(mac.links.allSatisfy { $0.coordinator.state.isCatchingUpAfterRestore })
            var edited = line
            edited["sourceNoteID"] = .reference(SourceNotes.chapters(["t1", "t2"]))
            world.write(edited, "open, secret", on: onMac ? mac : world.phone, at: 2_000)
            if !onMac { world.sync([world.phone]) }
            world.write(line, "open, more", on: onMac ? world.phone : mac, at: 2_100)
            if onMac { world.sync([world.phone]) }
            for link in ownFirst ? mac.links.reversed() : mac.links { mac.fetch(link) }
            XCTAssertEqual(mac.local.record(for: line.key)?.string("sourceNoteID"), "kept:trip:t1,trip:t2", name)
            let texts = mac.local.records.values.filter { $0.id.hasPrefix("line") }.compactMap { $0.string("text") }
            XCTAssertTrue(Set(texts).isSuperset(of: ["open, more", "open, secret"]), name)
        } } }
    }

    /// A chapter named since the backup was shared then and is private now: the
    /// shared zone's older copy names it too, but the restored Mac's words do
    /// not come from that copy. `page`: the shared chapter they are typed in.
    func testWordsAfterARestoreKeepAChapterThatWentPrivate() throws {
        for ownFirst in [false, true] { for page in ["t1", "t2"] {
            let world = try World(invited: false), name = "own zone first: \(ownFirst), typed in \(page)"
            for row in [F.trip("t3"), F.media("third", trip: "t3", place: "spot", day: Self.day)] { world.mac.macEdit(row) }
            world.mac.sharedTrips = ["t1", "t2", "t3"]
            var line = R.dayNote("line", day: Self.day, trip: "t1")
            world.write(line, "open", on: world.mac, at: 10)
            world.sync()
            let backup = Array(world.mac.local.records.values)
            var both = line
            both["sourceNoteID"] = .reference(SourceNotes.chapters(["t1", "t3"]))
            world.write(both, "open, three", on: world.phone, at: 20)
            world.sync()
            world.mac.sharedTrips = ["t1", "t2"]
            world.sync()
            world.write(both, "open, secret", on: world.phone, at: 2_000)
            world.sync([world.phone])

            try world.restoreMac(backup, at: 1_000)
            line["sourceNoteID"] = SourceNotes.rewritten(line.string("sourceNoteID"), inChapter: page).map { .reference($0) }
            world.write(line, "open, more", on: world.mac, at: 2_100)
            for link in ownFirst ? world.mac.links.reversed() : world.mac.links { world.mac.fetch(link) }
            world.sync()
            XCTAssertEqual(world.seen.filter { $0.contains("secret") }, [], name)
            XCTAssertEqual(world.partner.local.record(for: line.key)?.string("text"), "open, three", "\(name): the partner keeps what they had")
            for own in [world.mac, world.phone] {
                let texts = own.local.records.values.filter { $0.id.hasPrefix("line") }.compactMap { $0.string("text") }
                XCTAssertTrue(Set(texts).isSuperset(of: ["open, more", "open, secret"]), "\(name), \(own.kind)")
            }
            world.mac.sharedTrips = ["t1", "t2", "t3"]
            world.sync()
            XCTAssertEqual(world.partner.local.record(for: line.key)?.string("text"), "open, more", "\(name): goes once all are shared")
        } }
    }

    /// The same without a restore: the iPhone never heard that its line reached
    /// the own zone, changes it, and reads the shared zone's newer copy first.
    func testWordsWithoutAnAnswerKeepAChapterThatWentPrivate() throws {
        let world = try World(invited: false)
        for row in [F.trip("t3"), F.media("third", trip: "t3", place: "spot", day: Self.day)] { world.mac.macEdit(row) }
        world.mac.sharedTrips = ["t1", "t2", "t3"]
        world.sync()
        let line = R.dayNote("line", day: Self.day, trip: "t1")
        func named(_ trips: [String]) -> SyncRecord {
            var row = line
            row["sourceNoteID"] = .reference(SourceNotes.chapters(trips))
            return row
        }
        world.write(line, "open", on: world.phone, at: 10)
        world.loseAnswers(world.phone)
        world.mac.fetch(world.mac.own)
        world.write(named(["t1", "t3"]), "open, three", on: world.mac, at: 20)
        world.sync([world.mac])
        XCTAssertTrue(world.shown.contains("open, three"))
        world.mac.sharedTrips = ["t1", "t2"]
        world.sync([world.mac])
        world.write(named(["t1", "t3"]), "open, secret", on: world.mac, at: 30)
        world.sync([world.mac])
        world.write(named(["t1", "t2"]), "open, more", on: world.phone, at: 40)
        for link in world.phone.links { world.phone.fetch(link) }
        world.sync()
        XCTAssertEqual(world.seen.filter { $0.contains("secret") }, [])
        XCTAssertEqual(world.partner.local.record(for: line.key)?.string("text"), "open, three")
        for own in [world.mac, world.phone] {
            XCTAssertEqual(own.local.record(for: line.key)?.string("sourceNoteID"), SourceNotes.chapters(["t1", "t2", "t3"]), "\(own.kind)")
            let texts = own.local.records.values.filter { $0.id.hasPrefix("line") }.compactMap { $0.string("text") }
            XCTAssertTrue(Set(texts).isSuperset(of: ["open, more", "open, secret"]), "\(own.kind)")
        }
    }

    /// The iPhone's newer words and the Mac's later move of their chapter.
    func testAMoveDoesNotReplaceNewerWords() throws {
        for invited in [false, true] {
            for macFirst in [false, true] {
                let world = try World(invited: invited)
                let line = R.dayNote("line", day: Self.day, trip: "t1")
                world.write(line, "old", on: world.mac, at: 10)
                world.sync()
                world.write(line, "newer", on: world.phone, at: 40)
                world.write(Self.moved(line, to: "t2"), "old", on: world.mac, at: 50)
                world.sync([macFirst ? world.mac : world.phone], times: 1)
                world.sync()
                for own in [world.mac, world.phone] {
                    XCTAssertEqual(own.local.record(for: line.key)?.string("text"), "newer", "\(world)")
                    XCTAssertEqual(SourceNotes.trips(own.local.record(for: line.key)?.string("sourceNoteID")), ["t2"], "\(world)")
                }
            }
        }
    }

    /// A private chapter goes away on the Mac (part of another private one,
    /// a part of it leaves, or it is deleted), and perhaps comes back by Undo,
    /// while the iPhone, which has not heard of it, writes private words on its
    /// page into a line the partner has. They never go out, whichever device is
    /// heard first, and the writer has them on both.
    func testPrivateWordsWrittenWhileTheirChapterGoesAwayStayPrivate() throws {
        for invited in [false, true] { for to in ["t5", nil] { for undone in [false, true] { for macFirst in [false, true] { for named in [false, true] {
            let world = try World(invited: invited)
            let name = "\(world), into \(to ?? "nothing"), undone: \(undone), Mac first: \(macFirst), named before: \(named)"
            var line = R.dayNote("line", day: Self.day, trip: "t1")
            world.write(line, "open", on: world.mac, at: 10)
            world.sync()
            if named {
                line.setReference("sourceNoteID", SourceNotes.rewritten(line.string("sourceNoteID"), inChapter: "t2"))
                world.write(line, "open", on: world.mac, at: 12)
                world.sync()
                var gone = Self.moved(line, from: "t2", to: to)
                world.write(gone, "open", on: world.mac, at: 30)
                if undone {
                    gone.setReference("sourceNoteID", SourceNotes.restored(line.string("sourceNoteID"), over: gone.string("sourceNoteID")))
                    world.write(gone, "open", on: world.mac, at: 31)
                }
            }
            if to != nil { world.mac.macEdit(F.trip("t5")) }
            var edited = line
            edited.setReference("sourceNoteID", SourceNotes.rewritten(line.string("sourceNoteID"), inChapter: "t2"))
            world.write(edited, "open, secret", on: world.phone, at: 20)
            world.write(Self.earlierVersion("earlier", of: edited), "earlier secret", on: world.phone, at: 20)
            world.sync([macFirst ? world.mac : world.phone], times: 1)
            world.sync()
            XCTAssertEqual(world.seen.filter { $0.contains("secret") }, [], name)
            XCTAssertEqual(world.partner.local.record(for: line.key)?.string("text"), "open", "\(name): the partner keeps what they had")
            for own in [world.mac, world.phone] {
                let texts = own.local.records.values.filter { $0.id.hasPrefix("line") }.compactMap { $0.string("text") }
                XCTAssertTrue(texts.contains("open, secret"), "\(name): on the \(own.kind)")
                XCTAssertFalse(Set(SourceNotes.ids(own.local.record(for: line.key)?.string("sourceNoteID"))).isSubset(of: ["trip:t1"]), name)
            }
        } } } } }
    }

    /// Two devices change the chapters of one line before they meet: each
    /// merges it the other way round, or one takes back its merge while the
    /// other goes on writing where the words were. Private words stay private.
    func testChaptersChangedOnBothDevicesBeforeTheyMeet() throws {
        for invited in [false, true] { for macFirst in [false, true] { for undo in ["none", "Mac", "both"] {
            let world = try World(invited: invited), name = "\(world), Mac first: \(macFirst), undone on: \(undo)"
            for trip in ["t5", "t6"] { world.mac.macEdit(F.trip(trip)) }
            let line = R.dayNote("line", day: Self.day, trip: "t1")
            world.write(line, "open", on: world.mac, at: 10)
            world.sync()
            var both = line
            both.setReference("sourceNoteID", "kept:trip:t1,trip:t5,trip:t6")
            world.write(both, "open, secret", on: world.mac, at: 12)
            world.sync()
            func change(_ device: ModelDevice, from old: String, to new: String, undone: Bool, at seconds: Double) {
                var row = Self.moved(both, from: old, to: new)
                world.write(row, "open, secret", on: device, at: seconds)
                guard undone else { return }
                row.setReference("sourceNoteID", SourceNotes.restored(both.string("sourceNoteID"), over: row.string("sourceNoteID")))
                world.write(row, "open, secret", on: device, at: seconds + 1)
            }
            change(world.mac, from: "t5", to: "t6", undone: undo != "none", at: 20)
            change(world.phone, from: "t6", to: "t5", undone: undo == "both", at: 25)
            world.sync([macFirst ? world.mac : world.phone], times: 1)
            world.sync()
            XCTAssertEqual(world.seen.filter { $0.contains("secret") }, [], name)
            let sources = [world.mac, world.phone].map { $0.local.record(for: line.key)?.string("sourceNoteID") }
            XCTAssertEqual(sources[0], sources[1], name)
            XCTAssertFalse(Set(SourceNotes.trips(sources[0])).isDisjoint(with: ["t5", "t6"]), "\(name): \(sources[0] ?? "-")")
            XCTAssertEqual(world.mac.local.record(for: line.key)?.string("text"), "open, secret", name)
            XCTAssertEqual(world.partner.local.record(for: line.key)?.string("text"), "open", name)
        } } }
    }

    /// An iPhone still on 1.2.3 meets a line in the format of the update, in
    /// both zones: it stops and keeps what its person writes. Updated days
    /// later, it reads both zones again and sends what waited: nothing is lost,
    /// and no private word goes out.
    func testAnIPhoneThatUpdatesDaysLaterCatchesUpAndSendsWhatWaited() throws {
        for invited in [false, true] {
            let world = try World(invited: invited), name = "\(world)"
            func use(_ format: Int, on device: ModelDevice) throws {
                for link in device.links {
                    try link.coordinator.flush()
                    link.coordinator.formats = SyncDeviceRegistry(
                        file: link.coordinator.state.deviceListFile, deviceID: "\(ObjectIdentifier(device))", platform: "test",
                        appVersion: "\(format)", reads: format, oldestWritable: format
                    )
                }
            }
            let line = R.dayNote("line", day: Self.day, trip: "t1")
            for device in [world.mac, world.phone, world.partner] { try use(1, on: device) }
            world.write(line, "open", on: world.mac, at: 10)
            world.sync()
            XCTAssertEqual(world.partner.local.record(for: line.key)?.string("text"), "open", name)

            for device in [world.mac, world.partner] { try use(2, on: device) }
            world.write(R.dayNote("after", day: Self.day, trip: "t1"), "open, after the update", on: world.mac, at: 20)
            var private2 = line
            private2.setReference("sourceNoteID", SourceNotes.rewritten(line.string("sourceNoteID"), inChapter: "t2"))
            world.write(private2, "open, secret", on: world.mac, at: 21)
            world.sync([world.mac, world.partner])

            let mine = [
                (line, "open, more"), (R.dayNote("new", day: Self.day, trip: "t1"), "open, new"),
                (R.dayNote("hidden", day: Self.day, trip: "t2"), "secret, new")
            ]
            world.phone.links.forEach { world.phone.fetch($0) }
            for (row, text) in mine { world.write(row, text, on: world.phone, at: 1_000) }
            world.sync()
            for link in world.phone.links { XCTAssertEqual(link.coordinator.formats?.needsUpdate, true, "\(name), own zone: \(link.isOwnZone)") }
            for zone in [world.zone, world.ownZone] {
                let texts = Set(zone.records(of: .collectionMemory).compactMap { $0.string("text") })
                XCTAssertTrue(texts.isDisjoint(with: mine.map(\.1)), "\(name): nothing leaves before the update")
            }
            for (row, text) in mine { XCTAssertEqual(world.phone.local.record(for: row.key)?.string("text"), text, "\(name): waits here") }

            try use(2, on: world.phone)
            world.sync()
            XCTAssertEqual(world.seen.filter { $0.contains("secret") }, [], name)
            XCTAssertTrue(world.shown.isSuperset(of: ["open, after the update", "open, new"]), name)
            for own in [world.mac, world.phone] {
                let texts = Set(own.local.records.values.compactMap { $0.string("text") })
                XCTAssertTrue(texts.isSuperset(of: mine.map(\.1) + ["open, secret", "open, after the update"]), "\(name), \(own.kind): \(texts)")
                XCTAssertEqual(SourceNotes.trips(own.local.record(for: line.key)?.string("sourceNoteID")), ["t1", "t2"], "\(name), \(own.kind)")
            }
            for link in world.phone.links + world.mac.links { XCTAssertTrue(link.coordinator.formats?.needsUpdate == false, name) }
        }
    }

    /// The iPhone has a name that a zone's first copy of the same words lacks:
    /// it keeps the name and tells the others.
    func testTheIPhoneTellsANameAZoneDoesNotHave() throws {
        for invited in [false, true] {
            let world = try World(invited: invited)
            var line = R.dayNote("line", day: Self.day, trip: "t1")
            line["text"] = .string("open")
            line["updatedAt"] = .date(F.at(10))
            var named = line
            named.setReference("sourceNoteID", SourceNotes.chapters(["t1", "t2"]))
            world.phone.local.write(named)
            world.mac.macEdit(line)
            world.mac.syncOwnZone()
            world.phone.fetch(world.phone.own)
            world.phone.own.driver.send()
            world.mac.fetch(world.mac.own)
            for own in [world.mac, world.phone] { XCTAssertEqual(SourceNotes.trips(own.local.record(for: line.key)?.string("sourceNoteID")), ["t1", "t2"], "\(world), \(own.kind)") }
        }
    }

    /// An earlier version goes out only when its own chapters and its line's are
    /// shared. Without its line, or when it does not say its chapters (as up to
    /// 1.2.3), it waits.
    func testAnEarlierVersionWaitsForItsOwnChapters() {
        let line = R.dayNote("line", day: Self.day, trip: "t1")
        func waits(_ source: String?, line: SyncRecord?, shared: Set<String> = ["t1"]) -> Bool {
            var earlier = R.revision("earlier", of: "line", by: SyncAccountMap.localAlias)
            let type = SyncRecordType.collectionMemory
            earlier["reason"] = .string(source.map { SyncMerger.conflictReason(for: type, source: $0) } ?? "conflict:\(type.rawValue)")
            return SharingScopeResolver.waitsForItsSource(
                earlier, find: { $0 == line?.key ? line : nil }, photoIsShared: { _ in true }, tripIsShared: { shared.contains($0.id) }
            )
        }
        XCTAssertFalse(waits("kept:trip:t1", line: line))
        XCTAssertFalse(waits("", line: line))
        XCTAssertTrue(waits("kept:trip:t1", line: nil))
        XCTAssertTrue(waits("kept:trip:t1,trip:t2", line: line))
        XCTAssertFalse(waits("kept:trip:t1,trip:t2", line: line, shared: ["t1", "t2"]))
        XCTAssertTrue(waits(nil, line: line), "nobody knows from where")
        // Its line knows that t2 became part of t1.
        var merged = line
        merged.setReference("sourceNoteID", SourceNotes.moved("kept:trip:t1,trip:t2", from: "t2", to: "t1"))
        XCTAssertFalse(waits("kept:trip:t1,trip:t2", line: merged))
        XCTAssertEqual(SourceNotes.including("kept:trip:t2", in: "kept:trip:t1"), "kept:trip:t1,trip:t2")
        XCTAssertEqual(SourceNotes.including("", in: "kept:trip:t1"), "kept:trip:t1")
        XCTAssertEqual(SourceNotes.including(nil, in: "kept:trip:t1"), "kept:trip:t1,unknown")
    }

    /// A line is deleted on one device, or gone since an older backup, and comes
    /// back from a copy that never had its private words: the earlier version
    /// that has them stays with the writer. Every order of three zone steps.
    func testAnEarlierVersionStaysPrivateWhenItsLineWasDeletedAndComesBack() throws {
        for invited in [false, true] { for order in 0..<216 {
            let world = try World(invited: invited), name = "\(world), order \(order)"
            let line = R.dayNote("line", day: Self.day, trip: "t1")
            world.write(line, "open", on: world.mac, at: 10)
            world.sync()
            var named = line
            named.setReference("sourceNoteID", SourceNotes.rewritten(line.string("sourceNoteID"), inChapter: "t2"))
            world.write(named, "open, secret", on: world.mac, at: 20)
            world.write(line, "open, more", on: world.phone, at: 40)
            world.phone.own.driver.send()
            world.mac.fetch(world.mac.own)
            world.mac.local.remove(line.key)
            for step in [order % 6, order / 6 % 6, order / 36] {
                switch step {
                case 0: world.mac.syncOwnZone()
                case 1: world.mac.syncSharedZone()
                case 2: world.mac.fetch(world.mac.shared)
                case 3: world.phone.own.driver.send()
                case 4: world.phone.shared.driver.send()
                default: world.phone.links.forEach { world.phone.fetch($0) }
                }
                world.look()
            }
            world.sync()
            XCTAssertEqual(world.seen.filter { $0.contains("secret") }, [], name)
        } }
        for invited in [false, true] { for ownFirst in [false, true] { for edited in [false, true] {
            let world = try World(invited: invited), name = "\(world), own zone first: \(ownFirst), edited: \(edited)"
            let line = R.dayNote("line", day: Self.day, trip: "t1")
            world.write(line, "open", on: world.mac, at: 10)
            world.sync()
            let backup = Array(world.mac.local.records.values)
            var named = line
            named.setReference("sourceNoteID", SourceNotes.chapters(["t1", "t2"]))
            world.write(named, "open, secret", on: world.phone, at: 20)
            world.write(line, "open, more", on: world.mac, at: 40)
            world.sync()
            world.phone.phoneDelete(line.key)
            world.sync()
            try world.restoreMac(backup, at: 1_000)
            if edited { world.write(line, "open, again", on: world.mac, at: 2_000) }
            for link in ownFirst ? world.mac.links.reversed() : world.mac.links { world.mac.fetch(link) }
            world.sync()
            XCTAssertTrue(world.mac.has(.collectionMemory, "line"), name)
            XCTAssertTrue(world.mac.local.records.values.contains { $0.string("text") == "open, secret" }, "\(name): the writer has it")
            XCTAssertEqual(world.seen.filter { $0.contains("secret") }, [], name)
        } } }
    }

    /// Up to 1.2.3 a chapter merged away left no trace in the line. The other
    /// device may bring its old name back at the first meeting after the
    /// update: then the line waits, but its writer has it, and the partner
    /// keeps the copy there is.
    func testANameThatComesBackAfterTheUpdateHidesNothing() throws {
        for invited in [false, true] {
            let world = try World(invited: invited)
            var line = R.dayNote("line", day: Self.day, trip: "t1")
            world.write(line, "open", on: world.mac, at: 10)
            world.sync()
            // The iPhone's own change, not sent yet, still names the old chapter.
            line.setReference("sourceNoteID", "kept:trip:gone,trip:t1")
            world.write(line, "open", on: world.phone, at: 20)
            world.sync()
            world.write(line, "open, more", on: world.mac, at: 30)
            world.sync()
            for own in [world.mac, world.phone] { XCTAssertEqual(own.local.record(for: line.key)?.string("text"), "open, more", "\(world), \(own.kind)") }
            XCTAssertEqual(world.partner.local.record(for: line.key)?.string("text"), "open", "\(world)")
            XCTAssertTrue(world.shown.contains("open"), "\(world)")
        }
    }

    /// The partner has words from 1.2.2 that name no chapter: they stay, and
    /// later ones wait until this person's Mac named their chapters.
    func testOldWordsThePartnerHasStay() throws {
        try everywhere { world, device, name in
            let named = R.dayNote("old", day: Self.day)
            world.write(named, "first", on: device, at: 10)
            world.sync()
            world.forgetSources()
            world.write(R.collectionMemory("old", scope: "day", key: Self.day), "later", on: device, at: 11)
            world.sync()
            XCTAssertTrue(world.shown.contains("first"), name)
            XCTAssertFalse(world.seen.contains("later"), name)
            world.write(named, "later", on: world.mac, at: 11)
            world.sync()
            XCTAssertEqual(world.partner.local.record(for: named.key)?.string("text"), "later", name)
        }
    }

    /// Two devices of one person name an old line at the same time, one of
    /// them without the photo in the private chapter: the text waits.
    func testTwoNamesOfOneLineAreBothKept() throws {
        let bare = R.collectionMemory("line", scope: "day", key: Self.day)
        let some = R.dayNote("line", day: Self.day, trip: "t1")
        let all = R.collectionMemory("line", scope: "day", key: Self.day, source: SourceNotes.chapters(["t1", "t2"]))
        for (local, server) in [(some, all), (all, some)] {
            for base in [bare, nil] {
                XCTAssertEqual(SyncMerger.merge(base: base, local: local, server: server).merged.string("sourceNoteID"), all.string("sourceNoteID"))
            }
        }
    }

    /// An older copy that names the chapter from before a merge, a split or a
    /// delete does not bring that name back.
    func testAnOlderNameDoesNotComeBack() throws {
        let old = R.dayNote("line", day: Self.day, trip: "t1")
        for source in ["t2", nil].map({ SourceNotes.moved("kept:trip:t1", from: "t1", to: $0) }) {
            var new = R.collectionMemory("line", scope: "day", key: Self.day, source: source)
            new["updatedAt"] = .date(F.at(50))
            for (local, server) in [(old, new), (new, old)] {
                for base in [old, nil] {
                    XCTAssertEqual(SyncMerger.merge(base: base, local: local, server: server).merged.string("sourceNoteID"), source)
                }
            }
        }
        for invited in [false, true] {
            let world = try World(invited: invited)
            world.write(old, "open", on: world.mac, at: 10)
            world.sync()
            let name = SyncRecordName.make(type: old.type, id: old.id)
            let copy = try XCTUnwrap(world.zone.record(type: old.type, recordName: name))
            world.write(Self.moved(old, to: "t2"), "open", on: world.mac, at: 20)
            world.sync()
            XCTAssertFalse(world.shown.contains("open"), "\(world)")
            _ = world.zone.save(copy, recordName: name, systemFields: nil)
            world.sync()
            XCTAssertFalse(world.shown.contains("open"), "\(world): put back by a device with an old copy")
            XCTAssertEqual(SourceNotes.trips(world.mac.local.record(for: old.key)?.string("sourceNoteID")), ["t2"], "\(world)")
        }
    }

    func testTheNamesOfChapters() {
        XCTAssertEqual(SourceNotes.chapters(["b", "a"]), "kept:trip:a,trip:b")
        XCTAssertNil(SourceNotes.undoable(SourceNotes.chapters(["a"])), "no AI mark")
        XCTAssertEqual(SourceNotes.kept(SourceNotes.ids("kept:trip:a")), "kept:trip:a", "a rewrite keeps it")
        for bad in [[], [""], ["a,b"], ["a", "x,y"]] { XCTAssertEqual(SourceNotes.chapters(bad), SourceNotes.unknown) }
        XCTAssertEqual(SourceNotes.moved("kept:note,trip:a,trip:b", from: "a", to: "b"), "kept:note,2*trip:a>trip:b,trip:b")
        XCTAssertNil(SourceNotes.moved("kept:note,trip:ab", from: "a", to: "b"))
        XCTAssertNil(SourceNotes.moved(nil, from: "a", to: "b"))
        XCTAssertEqual(SourceNotes.moved("kept:trip:a", from: "a", to: nil), "kept:2*trip:a>deleted")
    }

    func testItGoesOnceItsPhotoIsShared() throws {
        try everywhere { world, device, name in
            world.write(R.photoNote("note", media: "private"), "note", on: device, at: 10)
            for row in Self.texts("x", from: "note") { world.write(row, "from it " + row.id, on: device, at: 11) }
            world.sync()
            XCTAssertEqual(world.seen.filter { $0.hasPrefix("from it") }, [], name)
            world.move("private", to: "t1", at: 20)
            world.sync()
            XCTAssertEqual(world.shown.filter { $0.hasPrefix("from it") }.count, 3, name)
        }
    }

    /// What the partner has stays; what is written after the photo went
    /// private waits, and nothing is lost for the writer.
    func testWhatIsThereStaysAndLaterEditsWait() throws {
        try everywhere { world, device, name in
            world.write(R.photoNote("note", media: "shared"), "note", on: device, at: 10)
            for row in Self.texts("x", from: "note") { world.write(row, "first " + row.id, on: device, at: 11) }
            world.sync()
            world.move("shared", to: "t2", at: 20)
            world.sync()
            for row in Self.texts("x", from: "note") { world.write(row, "later " + row.id, on: device, at: 21) }
            world.sync()
            XCTAssertEqual(world.shown.filter { $0.hasPrefix("first") }.count, 3, name)
            XCTAssertEqual(world.seen.filter { $0.hasPrefix("later") }, [], name)
            for own in [world.mac, world.phone] {
                // Held, a line about the other person's trip stays where it was written.
                for row in Self.texts("x", from: nil) where own === device || !(world.invited && row.id.hasPrefix("trip")) {
                    XCTAssertEqual(own.local.record(for: row.key)?.string("text"), "later " + row.id, name)
                }
            }
        }
    }

    /// Up to 1.2.1 an edit on one device cleared the source; it arrives after
    /// the update at the device that still knows it.
    func testAnEditThatClearedTheSourceDoesNotOpenTheText() throws {
        try everywhere { world, device, name in
            world.write(R.photoNote("note", media: "private"), "note", on: device, at: 10)
            for row in Self.texts("x", from: "note") { world.write(row, "secret first", on: device, at: 11) }
            world.sync([world.mac, world.phone])
            let other = device === world.mac ? world.phone : world.mac
            for row in Self.texts("x", from: nil) where !(world.invited && row.id.hasPrefix("trip")) {
                var cut = row
                cut["text"] = .string("secret edited")
                cut["updatedAt"] = .date(F.at(20))
                if other.kind == .mac { other.macEdit(cut) } else { other.phoneWrite(cut) }
            }
            if other.kind == .mac { other.syncOwnZone() } else { other.own.driver.send() }
            device.fetch(device.own)
            for row in Self.texts("x", from: nil) where !(world.invited && row.id.hasPrefix("trip")) {
                let here = device.local.record(for: row.key)
                XCTAssertEqual(here?.string("text"), "secret edited", "\(name), \(row.id)")
                XCTAssertEqual(here?.string("sourceNoteID"), "kept:note", "\(name), \(row.id)")
            }
            world.sync([device])
            XCTAssertEqual(world.seen.filter { $0.hasPrefix("secret") }, [], name)
        }
    }

    /// Words of several notes wait for all their photos, and what the partner
    /// has of them stays, also when only the source shares it.
    func testWordsOfSeveralNotesWaitForAllTheirPhotos() throws {
        try everywhere { world, device, name in
            for photo in ["private", "shared"] { world.write(R.photoNote("n-" + photo, media: photo), photo, on: device, at: 10) }
            let both = SourceNotes.kept(["n-private", "n-shared"])
            for row in Self.texts("both", from: both) { world.write(row, "both " + row.id, on: device, at: 11) }
            world.write(R.placeNote("named", placeKey: "a name no place has", source: "n-shared"), "first words", on: device, at: 11)
            world.sync()
            XCTAssertEqual(world.seen.filter { $0.hasPrefix("both") }, [], name)
            XCTAssertTrue(world.shown.contains("first words"), name)

            world.write(R.placeNote("named", placeKey: "a name no place has", source: both), "later words", on: device, at: 12)
            world.sync()
            XCTAssertTrue(world.shown.contains("first words"), "\(name): nothing is taken from the partner")
            XCTAssertFalse(world.seen.contains("later words"), name)
            world.move("private", to: "t1", at: 20)
            world.sync()
            XCTAssertEqual(world.shown.filter { $0.hasPrefix("both") }.count, 3, name)
            XCTAssertTrue(world.shown.contains("later words"), name)
        }
    }

    /// The shared zone has a text from before its source was named. A device
    /// that reads its own zone and then that copy keeps the source.
    func testAnOldSharedCopyDoesNotEraseTheSource() throws {
        try everywhere { world, device, name in
            world.write(R.photoNote("note", media: "private"), "note", on: device, at: 10)
            for row in Self.texts("x", from: SourceNotes.chapters(["t1"])) { world.write(row, "old", on: device, at: 11) }
            world.sync()
            world.forgetSources()
            XCTAssertEqual(world.zone.records(of: .collectionMemory).filter { $0.string("text") == "old" && $0.string("sourceNoteID") == nil }.count, 2, name)
            let named = SourceNotes.kept(["note"])
            for row in Self.texts("x", from: named) { world.write(row, "old", on: world.mac, at: 11) }
            world.sync()
            for kind in [ModelDevice.Kind.mac, .phone] {
                let fresh = try ModelDevice(kind: kind, isOwner: !world.invited, sharedZone: world.zone, ownZone: world.ownZone)
                fresh.sharedTrips = world.mac.sharedTrips
                fresh.fetch(fresh.own)
                fresh.fetch(fresh.shared)
                world.sync([fresh])
                // The invited person's line about the other's trip has no own copy.
                for row in Self.texts("x", from: nil) where !(world.invited && row.id.hasPrefix("trip")) {
                    XCTAssertEqual(fresh.local.record(for: row.key)?.string("sourceNoteID"), named, "\(name), new \(kind), \(row.id)")
                    world.write(fresh.local.record(for: row.key) ?? row, "secret " + row.id, on: fresh, at: 30)
                }
                world.sync([fresh, world.mac, world.phone, world.partner])
                XCTAssertEqual(world.seen.filter { $0.hasPrefix("secret") }, [], "\(name), new \(kind)")
            }
        }
    }

    func testATextWaitsWhileItsSourceIsUnknownHere() throws {
        try everywhere { world, device, name in
            for row in Self.texts("x", from: "note") { world.write(row, "from it " + row.id, on: device, at: 11) }
            world.sync()
            XCTAssertEqual(world.seen.filter { $0.hasPrefix("from it") }, [], name)
            world.write(R.photoNote("note", media: "shared"), "note", on: device, at: 12)
            world.sync()
            XCTAssertEqual(world.shown.filter { $0.hasPrefix("from it") }.count, 3, name)
        }
    }

    /// Random days: notes, texts and edits on both devices, syncs in any
    /// order, an unreachable zone, and a third photo that moves in and out of
    /// the share meanwhile.
    func testRandomDays() throws {
        for seed in 0..<80 {
            var random = OwnZoneRandom(seed: UInt64(seed))
            let world = try World(invited: seed % 2 == 1)
            var written: [(SyncRecord, String, ModelDevice)] = []
            for step in 0..<30 {
                let device = random.chance(0.5) ? world.mac : world.phone, now = Double(100 + step)
                switch random.pick(Array(0..<8)) {
                case 0, 1, 2:
                    let photo = random.pick(["private", "shared"])
                    let note = R.photoNote("note\(step)", media: photo), text = "\(photo) \(step)"
                    if random.chance(0.8) { world.write(note, photo + " note \(step)", on: device, at: now) }
                    // Some typed about the day, in the photo's chapter.
                    let typed = R.dayNote("typed\(step)", day: Self.day, trip: photo == "private" ? "t2" : "t1")
                    let row = random.pick(Self.texts("\(step)", from: note.id) + [typed])
                    world.write(row, text, on: device, at: now)
                    // Written after the text, as when a zone brings them in that order.
                    if device.local.record(for: note.key) == nil { world.write(note, photo + " note \(step)", on: device, at: now) }
                    written.append((row, text, device))
                case 3:
                    guard !written.isEmpty else { continue }
                    let index = random.pick(Array(written.indices)), old = written[index]
                    written[index].1 = "\(old.1.split(separator: " ")[0]) \(step)"
                    world.write(old.0, written[index].1, on: old.2, at: now)
                case 4: world.move("moving", to: random.pick(["t1", "t2"]), at: now)
                case 5:
                    world.ownZone.isReachable = false
                    world.sync([device], times: 1)
                    world.ownZone.isReachable = true
                default: world.sync([random.pick([world.mac, world.phone, world.partner])], times: 1)
                }
            }
            world.sync()
            XCTAssertEqual(world.seen.filter { $0.hasPrefix("private") }, [], "seed \(seed), \(world)")
            for (row, text, _) in written where text.hasPrefix("shared") {
                XCTAssertTrue(world.shown.contains(text), "seed \(seed), \(world): \(row.id) of a shared photo arrives")
            }
            for (row, text, device) in written {
                XCTAssertEqual(device.local.record(for: row.key)?.string("text"), text, "seed \(seed), \(world)")
            }
        }
    }

    /// Lines changed on shared and private chapters' pages of both devices,
    /// lines that are deleted, chapters that become part of others, are split
    /// or deleted, and Undo of that, one that stops being shared, saves
    /// whose answer is lost, and each zone read and sent on its own, in any
    /// order: no private word is ever shown, and the devices agree.
    /// For more days: MOMENTS_LINE_DAYS and MOMENTS_LINE_FIRST, and
    /// MOMENTS_LINE_GAP for the seconds between two steps.
    func testRandomPagesAndZones() throws { try randomDays(restoring: false) }

    /// The same, and the Mac goes back to an older backup, writes at once on
    /// some days, and reads the shared or its own zone first.
    func testRandomPagesAndZonesWithARestore() throws { try randomDays(restoring: true) }

    private func randomDays(restoring: Bool) throws {
        let setting = ProcessInfo.processInfo.environment
        let days = setting["MOMENTS_LINE_DAYS"].flatMap(Int.init) ?? 150, first = setting["MOMENTS_LINE_FIRST"].flatMap(Int.init) ?? 0
        // Seconds between two steps: words within five minutes of a restore
        // count as new, so a day of short steps does not prove them all.
        let gap = setting["MOMENTS_LINE_GAP"].flatMap(Int.init) ?? 1
        var staleDays = 0, leftDays = 0
        for seed in first..<(first + days) {
            var stale = 0, left = 0
            var random = OwnZoneRandom(seed: UInt64(seed))
            let world = try World(invited: seed % 2 == 1)
            var words: [(line: String, word: String)] = [], thirdIsShared = !world.invited
            if !world.invited {
                for row in [F.trip("t3"), F.media("third", trip: "t3", place: "spot", day: Self.day)] { world.mac.macEdit(row) }
                world.mac.sharedTrips = ["t1", "t3"]
                world.sync()
            }
            func trip(of page: String, on device: ModelDevice) -> String {
                device.local.record(for: SyncRecordKey(.mediaItem, page == "open" ? "shared" : "private"))!.string("tripID")!
            }
            var backup: [SyncRecord] = [], backupTrips = Set<String>(), partnerHad: [String: [String]] = [:], partnerNames: [String: [String]] = [:], mergedAway = Set<String>(), deletedLines = Set<String>()
            let backupStep = restoring ? random.pick(Array(0..<12)) : -1, restoreStep = restoring ? backupStep + random.pick(Array(1..<13)) : -1
            func writeOnThirdPage(_ device: ModelDevice, _ id: String, _ step: Int, at now: Double) {
                guard var row = device.local.record(for: SyncRecordKey(.collectionMemory, id)) else { return }
                let word = "\(thirdIsShared ? "open" : "secret")\(step)."
                row["sourceNoteID"] = SourceNotes.rewritten(row.string("sourceNoteID"), inChapter: "t3").map { .reference($0) }
                world.write(row, row.string("text")! + word, on: device, at: now)
                words.append((id, word))
            }
            /// A line the partner has stays while a chapter it names there is
            /// shared and has photos, and never goes back to words it had before.
            func notePartnersLines(_ step: Int) {
                let lines = Dictionary(uniqueKeysWithValues: world.zone.records(of: .collectionMemory).map { ($0.id, $0) })
                for (id, line) in lines {
                    let text = line.string("text")!
                    if partnerHad[id]?.last != text {
                        XCTAssertFalse(partnerHad[id]?.contains(text) == true && !deletedLines.contains(id), "seed \(seed), \(world), step \(step): BACK \(id) \(text) after \(partnerHad[id]!)")
                        partnerHad[id, default: []].append(text)
                    }
                    partnerNames[id] = SourceNotes.trips(line.string("sourceNoteID"))
                }
                let withPhotos = Set(world.mac.local.records.values.filter { $0.type == .mediaItem }.compactMap { $0.string("tripID") })
                let shared = (world.invited ? world.partner : world.mac).sharedTrips.intersection(withPhotos)
                // An iPhone that hears late that a trip ended takes out what it
                // still knows under it, also what has moved on. It comes back
                // (HELD and the photos, below).
                let mayComeBack = world.mac.sharingList?.entries.values.contains { !$0.shared } == true
                for id in partnerHad.keys where lines[id] == nil && !deletedLines.contains(id) {
                    XCTAssertTrue(mayComeBack && step < 25 || shared.isDisjoint(with: partnerNames[id]!), "seed \(seed), \(world), step \(step): AWAY \(id) \(partnerHad[id]!) \(partnerNames[id]!)")
                    partnerHad[id] = nil
                    left += 1
                }
            }
            var undo: (page: String, old: String, new: String, isSplit: Bool, sources: [String: String])?
            for step in 0..<25 {
                let now = Double(100 + step * gap)
                // Now and then the list of shared trips does not land, or the
                // iPhone acts on it late.
                let listFails = (seed + step) % 12 < 5
                world.mac.own.coordinator.holdLocalSave = { listFails && $0 == ModelDevice.sharingListKey }
                world.phone.actsOnSharingList = (seed + step) % 5 > 1
                if step == backupStep { backup = Array(world.mac.local.records.values); backupTrips = world.mac.sharedTrips }
                if step == backupStep, thirdIsShared, random.chance(0.4) {
                    // Since the backup, the iPhone names a chapter in a line of
                    // both zones, and then that chapter stops being shared.
                    if let line = backup.filter({ $0.type == .collectionMemory }).min(by: { $0.id < $1.id }) {
                        world.sync()
                        writeOnThirdPage(world.phone, line.id, step, at: now)
                        world.sync()
                    }
                    thirdIsShared = false
                    world.mac.sharedTrips.remove("t3")
                    world.sync()
                }
                if step == restoreStep {
                    // What was only on the lost Mac went with it.
                    let left: String = (backup + world.phone.local.records.values + [world.zone, world.ownZone].flatMap { $0.records(of: .collectionMemory) + $0.records(of: .memoryRevision) })
                        .compactMap { $0.string("text") }.joined()
                    words.removeAll { !left.contains($0.word) }
                    try world.restoreMac(backup, at: now - 0.5)
                    undo = nil
                    // The backup may still have a chapter from before a merge.
                    world.mac.sharedTrips.formUnion(thirdIsShared ? backupTrips : backupTrips.subtracting(["t3"]))
                    let lines = backup.filter { $0.type == .collectionMemory }.sorted { $0.id < $1.id }
                    if !lines.isEmpty, random.chance(0.7) {
                        var row = random.pick(lines)
                        row["sourceNoteID"] = SourceNotes.rewritten(row.string("sourceNoteID"), inChapter: trip(of: "open", on: world.mac)).map { .reference($0) }
                        world.write(row, row.string("text")! + "openR.", on: world.mac, at: now)
                        words.append((row.id, "openR."))
                    }
                    for link in seed / 2 % 2 == 0 ? world.mac.links : world.mac.links.reversed() where random.chance(0.8) { world.mac.fetch(link) }
                    world.look()
                }
                let device = random.chance(0.5) ? world.mac : world.phone
                switch random.pick(Array(0..<12)) {
                case 0, 1, 2:
                    let page = random.pick(["open", "open", "secret"]), word = "\(page)\(step)."
                    let here = trip(of: page, on: device)
                    let lines = device.local.records.values.filter { $0.type == .collectionMemory }.sorted { $0.id < $1.id }
                    if lines.count < 2 || random.chance(0.1) {
                        world.write(R.dayNote("line\(step)", day: Self.day, trip: here), word, on: device, at: now)
                        words.append(("line\(step)", word))
                    } else {
                        var row = random.pick(lines)
                        row["sourceNoteID"] = SourceNotes.rewritten(row.string("sourceNoteID"), inChapter: here).map { .reference($0) }
                        world.write(row, row.string("text")! + word, on: device, at: now)
                        words.append((row.id, word))
                    }
                case 3 where undo != nil && random.chance(0.4):
                    // The Mac takes the last such change back.
                    let last = undo!
                    undo = nil
                    if last.page == "open" {
                        world.mac.sharedTrips.insert(last.old)
                        if !last.isSplit { world.mac.sharedTrips.remove(last.new) }
                        mergedAway.remove(last.old)
                        mergedAway.insert(last.new)
                    }
                    for photo in ["shared", "beside", "private", "moving"] where world.mac.local.record(for: SyncRecordKey(.mediaItem, photo))?.string("tripID") == last.new { world.move(photo, to: last.old, at: now) }
                    for (id, source) in last.sources.sorted(by: { $0.key < $1.key }) {
                        guard var row = world.mac.local.record(for: SyncRecordKey(.collectionMemory, id)) else { continue }
                        row.setReference("sourceNoteID", SourceNotes.restored(source, over: row.string("sourceNoteID")))
                        row["updatedAt"] = .date(F.at(now))
                        world.mac.macEdit(row)
                    }
                case 3 where random.chance(0.4):
                    // A chapter becomes part of another one on the Mac. Which
                    // ones are shared, only the owner's Mac says.
                    let page = world.invited ? "secret" : random.pick(["open", "secret"])
                    let new = "\(page)-\(step)", old = trip(of: page, on: world.mac)
                    world.mac.macEdit(F.trip(new))
                    // Or only a part of it leaves, and both are shared.
                    let split = page == "open" && random.chance(0.5)
                    if !split, page == "open" { mergedAway.insert(old) }
                    if page == "open" { world.mac.sharedTrips.insert(new) }
                    if page == "open", !split { world.mac.sharedTrips.remove(old) }
                    for photo in page == "open" ? (split ? ["shared"] : ["shared", "beside"]) : ["private", "moving"] { world.move(photo, to: new, at: now) }
                    // Or it is deleted, and its photos go to a new one by hand.
                    let isDeleted = page == "secret" && random.chance(0.3)
                    undo = (page, old, new, split, [:])
                    for var row in world.mac.local.records.values where row.type == .collectionMemory {
                        guard let source = SourceNotes.moved(row.string("sourceNoteID"), from: old, to: isDeleted ? nil : new) else { continue }
                        undo?.sources[row.id] = row.string("sourceNoteID")
                        row["sourceNoteID"] = .reference(source)
                        row["updatedAt"] = .date(F.at(now))
                        world.mac.macEdit(row)
                    }
                case 4 where !world.invited && random.chance(0.2):
                    thirdIsShared = false
                    world.mac.sharedTrips.remove("t3")
                case 4 where !world.invited && random.chance(0.5):
                    let writer = restoring ? device : world.mac
                    // Words typed on an iPhone that no list has reached yet
                    // can't be known to be private.
                    guard writer.sharingList?.sharedTripIDs.contains("t3") == thirdIsShared else { continue }
                    guard let line = writer.local.records.values.filter({ $0.type == .collectionMemory }).min(by: { $0.id < $1.id }) else { continue }
                    writeOnThirdPage(writer, line.id, step, at: now)
                case 8 where random.chance(0.3):
                    // One device deletes a line. An unsent edit on the other one
                    // may bring it back, or go with it.
                    guard let line = device.local.records.values.filter({ $0.type == .collectionMemory }).min(by: { $0.id < $1.id }) else { continue }
                    deletedLines.insert(line.id)
                    if device.kind == .mac { device.local.remove(line.key) } else { device.phoneDelete(line.key) }
                case 9: world.loseAnswers(device)
                case 10: device.fetch(device.own)
                case 5: device.fetch(device.shared)
                case 6: if device.kind == .mac { device.syncOwnZone() } else { device.own.driver.send() }
                case 7: if device.kind == .mac { device.syncSharedZone() } else { device.shared.driver.send() }
                default: world.sync([random.pick([world.mac, world.phone, world.partner])], times: 1)
                }
                world.look()
                notePartnersLines(step)
            }
            world.mac.own.coordinator.holdLocalSave = nil
            world.phone.actsOnSharingList = true
            for step in 24...25 { world.sync(); notePartnersLines(step) }
            let name = "seed \(seed), \(world)"
            XCTAssertEqual(world.seen.filter { $0.contains("secret") }, [], name)
            let kept = [world.mac, world.phone].flatMap { $0.local.records.values.compactMap { $0.string("text") } }.joined()
            XCTAssertEqual(words.filter { !kept.contains($0.word) && !deletedLines.contains($0.line) }.map(\.word), [], "\(name): lost")
            let rows = [world.mac, world.phone].map { device in
                device.local.records.values.filter { $0.type == .collectionMemory && !deletedLines.contains($0.id) }.map { "\($0.id) \($0.string("text")!) \($0.string("sourceNoteID") ?? "-")" }.sorted()
            }
            XCTAssertEqual(rows[0], rows[1], name)
            // Held only while one of its chapters is not shared, or went with
            // the lost Mac before any zone had it.
            let shared = (world.invited ? world.partner : world.mac).sharedTrips
            for row in world.mac.local.records.values where row.type == .collectionMemory && !deletedLines.contains(row.id) {
                let trips = SourceNotes.trips(row.string("sourceNoteID"))
                if !mergedAway.isDisjoint(with: trips), mergedAway.union(shared).isSuperset(of: trips) { stale += 1 }
                guard Set(trips).isSubset(of: shared), !SourceNotes.ids(row.string("sourceNoteID")).contains("deleted"), trips.allSatisfy({ world.mac.has(.trip, $0) }) else { continue }
                XCTAssertEqual(partnerHad[row.id]?.last, row.string("text"), "\(name): HELD \(row.id) \(trips)")
            }
            if !world.invited {
                let photos = world.mac.local.records.values.filter { $0.type == .mediaItem && shared.contains($0.string("tripID") ?? "") }
                XCTAssertEqual(world.zone.records(of: .mediaItem).map(\.id).sorted(), photos.map(\.id).sorted(), "\(name): photos")
            }
            if stale > 0 { staleDays += 1 }
            if left > 0 { leftDays += 1 }
        }
        if setting["MOMENTS_LINE_DAYS"] != nil { print("RESULT days \(days), with a line that waits for good for a chapter merged away: \(staleDays), whose partner's copy left with its last chapter: \(leftDays)") }
    }
}
