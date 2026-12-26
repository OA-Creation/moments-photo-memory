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
            XCTAssertEqual(world.seen.filter { $0.hasPrefix("typed") }.count, 3, "\(name): without a source, as before")
            // A line about the other person's trip has only the shared zone to
            // travel through (``OwnZoneScope``): held, it stays where it was written.
            for row in Self.texts("private", from: nil) where !(world.invited && row.id.hasPrefix("trip")) {
                XCTAssertTrue(world.mac.has(row.type, row.id) && world.phone.has(row.type, row.id), "\(name): on the person's own devices")
            }
        }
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
                    let row = random.pick(Self.texts("\(step)", from: note.id))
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
