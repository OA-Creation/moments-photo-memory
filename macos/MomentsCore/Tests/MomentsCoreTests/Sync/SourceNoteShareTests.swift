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
        let mac: ModelDevice, phone: ModelDevice, partner: ModelDevice, invited: Bool
        /// Every text that was in the shared zone at some time.
        private(set) var seen = Set<String>()

        /// "shared" and "beside" are in the shared trip, "private" is not,
        /// "moving" starts outside; all are of one day and one place.
        init(invited: Bool) throws {
            self.invited = invited
            let trip: [SyncRecord] = [F.trip("t1"), F.place("spot", name: "Spot")]
            func photo(_ id: String, _ trip: String) -> SyncRecord { F.media(id, trip: trip, place: "spot", day: SourceNoteShareTests.day) }
            let mine: [SyncRecord] = [F.trip("t2"), photo("private", "t2"), photo("moving", "t2")]
            mac = try ModelDevice(kind: .mac, isOwner: !invited, sharedZone: zone, ownZone: ownZone, records: invited ? mine : trip + mine)
            phone = try ModelDevice(kind: .phone, isOwner: !invited, sharedZone: zone, ownZone: ownZone)
            partner = try ModelDevice(kind: .mac, isOwner: invited, sharedZone: zone, ownZone: InMemorySyncServer(), records: invited ? trip : [])
            (invited ? partner : mac).sharedTrips = ["t1"]
            (invited ? partner : mac).macEdit(photo("beside", "t1"))
            sync()
            mac.macEdit(photo("shared", "t1"))
            sync()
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
                    let revision = R.revision("earlier-" + row.id, of: row.id, by: SyncAccountMap.localAlias)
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
            world.write(line("a", ["t1"]), "open, edited", on: world.mac, at: 13)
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
            let revision = R.revision("earlier", of: "line", by: SyncAccountMap.localAlias)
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
            for (moved, both) in [("kept:trip:t3", "kept:trip:t2,trip:t3"), ("kept:deleted", "kept:deleted,trip:t2")] {
                for (local, server) in [(edited, line("open", moved, at: 30)), (line("open", moved, at: 30), edited)] {
                    let merged = SyncMerger.merge(base: base, local: local, server: server).merged
                    XCTAssertEqual(merged.string("text"), "open, secret")
                    XCTAssertEqual(merged.string("sourceNoteID"), both)
                }
            }
        }
        XCTAssertEqual(SourceNotes.merged("kept:a", "kept:b", base: "kept:a,b"), "kept:a,b", "never without a source")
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
                world.write(R.dayNote("line", day: Self.day, trip: "t2"), "old", on: world.mac, at: 50)
                world.sync([macFirst ? world.mac : world.phone], times: 1)
                world.sync()
                for own in [world.mac, world.phone] {
                    XCTAssertEqual(own.local.record(for: line.key)?.string("text"), "newer", "\(world)")
                    XCTAssertEqual(own.local.record(for: line.key)?.string("sourceNoteID"), "kept:trip:t2", "\(world)")
                }
            }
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
        for source in [SourceNotes.chapters(["t2"]), SourceNotes.moved("kept:trip:t1", from: "t1", to: nil)] {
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
            world.write(R.dayNote("line", day: Self.day, trip: "t2"), "open", on: world.mac, at: 20)
            world.sync()
            XCTAssertFalse(world.shown.contains("open"), "\(world)")
            _ = world.zone.save(copy, recordName: name, systemFields: nil)
            world.sync()
            XCTAssertFalse(world.shown.contains("open"), "\(world): put back by a device with an old copy")
            XCTAssertEqual(world.mac.local.record(for: old.key)?.string("sourceNoteID"), SourceNotes.chapters(["t2"]), "\(world)")
        }
    }

    func testTheNamesOfChapters() {
        XCTAssertEqual(SourceNotes.chapters(["b", "a"]), "kept:trip:a,trip:b")
        XCTAssertNil(SourceNotes.undoable(SourceNotes.chapters(["a"])), "no AI mark")
        XCTAssertEqual(SourceNotes.kept(SourceNotes.ids("kept:trip:a")), "kept:trip:a", "a rewrite keeps it")
        for bad in [[], [""], ["a,b"], ["a", "x,y"]] { XCTAssertEqual(SourceNotes.chapters(bad), SourceNotes.unknown) }
        XCTAssertEqual(SourceNotes.moved("kept:note,trip:a,trip:b", from: "a", to: "b"), "kept:note,trip:b")
        XCTAssertNil(SourceNotes.moved("kept:note,trip:ab", from: "a", to: "b"))
        XCTAssertNil(SourceNotes.moved(nil, from: "a", to: "b"))
        XCTAssertEqual(SourceNotes.moved("kept:trip:a", from: "a", to: nil), "kept:deleted")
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
}
