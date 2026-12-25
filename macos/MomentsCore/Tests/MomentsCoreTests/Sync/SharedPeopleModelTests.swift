import XCTest
@testable import MomentsCore

/// Random days in ``SharedPeopleWorld``: nobody gets what is a third
/// person's, and nobody loses anything because a third person is there.
final class SharedPeopleModelTests: XCTestCase {
    private typealias F = SyncFixtures
    private typealias World = SharedPeopleWorld

    static func run(seed: UInt64, steps: Int = 110, placesAreSecret: Bool = false, isAlone: Bool = false) throws -> SharedPeopleWorld {
        var random = GuestRunGenerator(seed: seed)
        let world = World(isAlone: isAlone)
        world.placesAreSecret = placesAreSecret
        // TRACE=Memory=s12 follows one record through the log.
        if let parts = ProcessInfo.processInfo.environment["TRACE"]?.components(separatedBy: "="), let type = SyncRecordType(rawValue: parts[0]) { world.followed = SyncRecordKey(type, parts[1]) }
        for _ in 0..<2 { for device in world.devices { try world.pass(device) } }
        for step in 0..<steps {
            world.clock += 1
            let now = F.at(world.clock), id = "s\(step)"
            let device: World.Device = Int.random(in: 0..<5, using: &random) < 3 ? world.mine.randomElement(using: &random)! : world.device(of: World.others.randomElement(using: &random)!)
            let isMine = device.account == World.me, alias = World.alias
            func some(_ type: SyncRecordType, _ wanted: (SyncRecord) -> Bool = { _ in true }) -> SyncRecord? { device.all(type).filter(wanted).randomElement(using: &random) }
            func somePhoto() -> SyncRecord? { (seed % 2 == 0 ? some(.mediaItem) { $0.id.hasPrefix("f") } : nil) ?? some(.mediaItem) }
            func isOwn(_ row: SyncRecord) -> Bool { (row.string("ownerAccountID") ?? row.string("authorAccountID") ?? alias) == alias }
            let person = (World.guests + [World.host]).randomElement(using: &random)!
            var did = ""
            // Every other day is mostly about one file that several people have.
            let choice = seed % 2 == 0 && Int.random(in: 0..<4, using: &random) > 0
                ? [0, 0, 4, 4, 5, 8, 8, 10, 10, 11, 15, 18, 19, 21, 22, 25, 26, 27, 28, 29, 30, 30].randomElement(using: &random)! : Int.random(in: 0..<31, using: &random)
            if isAlone, World.guests.contains(device.account) || device.account == World.host || [19, 27, 29].contains(choice) { continue }
            switch choice {
            case 0, 1:
                if let photo = somePhoto() {
                    let words = F.memory(id, media: photo.id, text: world.text("words", by: device), at: world.clock)
                    world.write(words, on: device)
                    if isMine { world.remember(SyncRecordKey(.memory, id), on: photo.id); world.type(words, on: device) }
                    did = "words \(id) on \(photo.id)"
                }
            case 2, 3:
                if let memory = some(.memory) {
                    let parent = some(.comment) { $0.string("memoryID") == memory.id }
                    world.write(F.comment(id, memory: memory.id, parent: parent?.id, text: world.text("reply", by: device), at: world.clock), on: device)
                    did = "reply \(id) to \(memory.id)/\(parent?.id ?? "-")"
                }
            case 4:
                if var words = some([.memory, .comment, .collectionMemory].randomElement(using: &random)!, isOwn) {
                    let version = SyncRecord(type: .memoryRevision, id: id, fields: ["memoryID": .reference(words.id), "text": words["text"]!, "editedBy": .string(alias), "editedAt": .date(now), "baseRevision": .int(1), "reason": .string("edit")])
                    world.write(version, on: device)
                    words["text"] = .string(world.text("edited", by: device)); words["updatedAt"] = .date(now)
                    if isMine { world.type(words, on: device) } else { device.library.write(words) }
                    did = "edit \(words.key)"
                }
            case 5:
                if let words = some([.memory, .comment, .photoNote].randomElement(using: &random)!, isOwn) { world.deleteWords(words.key, on: device); did = "delete \(words.key)" }
            case 6:
                if let photo = some(.mediaItem) {
                    world.write(F.favorite(media: photo.id, on: true, at: world.clock), on: device)
                    var tag = F.tag("tag-" + id, name: "tag of \(device.account)"); tag["updatedBy"] = .string(alias)
                    let known = Bool.random(using: &random) ? some(.tag) : nil
                    if known == nil { world.write(tag, on: device) }
                    var link = F.mediaTag(media: photo.id, tag: (known ?? tag).id); link["updatedBy"] = .string(alias)
                    // Tagged like that already: the app changes nothing.
                    guard device.library.record(for: link.key) == nil else { break }
                    world.write(link, on: device)
                    did = "tag \(link.id)"
                }
            case 7:
                // Somebody else's photo, at a pin of theirs.
                if !isMine, let trip = some(.trip) {
                    world.write(world.place("place-" + id, by: device.account), on: device)
                    world.addPhoto("photo-" + id, trip: trip.id, place: "place-" + id, on: device)
                    did = "photo-\(id) in \(trip.id)"
                }
            case 8, 9:
                // One of three files that several of them have.
                if !isMine, let trip = some(.trip) {
                    let file = "f\(Int.random(in: 0..<3, using: &random))"
                    if device.library.record(for: SyncRecordKey(.mediaItem, file)) == nil { world.addPhoto(file, trip: trip.id, on: device); did = "file \(file) in \(trip.id)" }
                }
            case 10:
                if !isMine, let photo = some(.mediaItem, isOwn), photo.id != "h0" { world.delete(photo.key, on: device); did = "takes \(photo.id) back" }
            case 11:
                if isMine, Bool.random(using: &random) {
                    // The same file, into a chapter of mine that nobody has.
                    let file = "f\(Int.random(in: 0..<3, using: &random))"
                    if device.library.record(for: SyncRecordKey(.mediaItem, file)) == nil { world.addPhoto(file, trip: "private", on: device); did = "my copy of \(file)" }
                }
            case 12, 13:
                if isMine, let photo = some(.mediaItem) {
                    world.write(world.note(id: id, on: photo.id, by: device), on: device)
                    let words = Bool.random(using: &random)
                        ? world.chapterText(id: "text-" + id, scope: "trip", key: ["t0", "t1"].randomElement(using: &random)!, source: id, by: device)
                        : world.chapterText(id: "text-" + id, scope: "day", key: "2023-11-14", source: id, by: device)
                    world.write(words, on: device)
                    if Bool.random(using: &random) { world.delete(SyncRecordKey(.photoNote, id), on: device) }
                    did = "note \(id) on \(photo.id) and text"
                }
            case 14:
                if isMine, let photo = some(.mediaItem, { $0.string("tripID") == "t0" }) { world.chooseCover(photo.id, trip: "t0", on: device); did = "cover \(photo.id)" }
            case 15:
                if isMine, var photo = (seed % 2 == 0 ? some(.mediaItem) { isOwn($0) && $0.id.hasPrefix("f") } : nil) ?? some(.mediaItem, isOwn) {
                    photo["tripID"] = .reference(["t0", "t1", "private", "h"].randomElement(using: &random)!)
                    guard device.library.record(for: SyncRecordKey(.trip, photo.string("tripID")!)) != nil else { break }
                    photo["updatedAt"] = .date(now); photo["updatedBy"] = .string(alias)
                    device.library.write(photo)
                    world.moved.insert(photo.id)
                    did = "\(photo.id) to \(photo.string("tripID")!)"
                }
            case 16:
                // My photo at a place somebody named, or anybody renames one.
                if isMine, Bool.random(using: &random), var photo = some(.mediaItem, isOwn), let place = some(.place) {
                    photo["placeID"] = .reference(place.id); photo["updatedAt"] = .date(now); photo["updatedBy"] = .string(alias)
                    device.library.write(photo)
                    did = "\(photo.id) at \(place.id)"
                } else if let place = some(.place) { device.library.write(world.place(place.id, by: device.account, name: place.string("name") == "" ? nil : "place of \(device.account)")); did = "names \(place.id)" }
            case 17:
                // Two places become one: the app copies the name.
                if isMine, let source = some(.place), let target = some(.place), let name = target.string("name") {
                    world.write(SyncRecord(type: .placeOverride, id: source.id + ":" + alias, fields: ["placeID": .reference(source.id), "accountID": .string(alias), "nameOverride": .string(name), "updatedAt": .date(now), "updatedBy": .string(alias)]), on: device)
                    did = "merge \(source.id) into \(target.id)"
                }
            case 18:
                if isMine {
                    let who = World.others[Int.random(in: 0..<3, using: &random)], trip = ["t0", "t1"].randomElement(using: &random)!
                    if !world.scope[who]!.contains(trip) { world.sharedAgain.insert(who) }
                    world.moved.insert(trip)
                    world.scope[who]!.formSymmetricDifference([trip])
                    did = "\(who) now has \(world.scope[who]!.sorted())"
                }
            case 19:
                if world.zones[person]!.isEnded { world.startAgain(person); did = "begins again with \(person)" } else if Int.random(in: 0..<3, using: &random) == 0 { world.end(person); did = "ends with \(person)" }
            case 20:
                if device.account == World.partner {
                    var wish = some(.wishlistPlace) ?? SyncRecord(type: .wishlistPlace, id: "wish", fields: ["displayName": .string("Lake"), "proposedByAccountID": .string(alias), "createdAt": .date(now)])
                    wish["reason"] = .string(world.text("wish", by: device)); wish["updatedAt"] = .date(now); wish["updatedBy"] = .string(alias)
                    world.write(wish, on: device)
                    did = "wish"
                } else if isMine, var wish = some(.wishlistPlace), let trip = some(.trip) {
                    wish["visitedAt"] = .date(now); wish["visitedTripID"] = .reference(trip.id); wish["updatedAt"] = .date(now); wish["updatedBy"] = .string(alias)
                    device.library.write(wish)
                    did = "wish visited in \(trip.id)"
                }
            case 21: device.isOnline.toggle(); did = "online: \(device.isOnline)"
            case 22:
                if isMine { try world.pass(device, limit: Int.random(in: 1..<4, using: &random)); did = "closed while reading" }
            case 23:
                if Int.random(in: 0..<3, using: &random) == 0 { try world.reset(1); did = "device 2 from nothing" }
            case 24:
                if isMine, let photo = some(.mediaItem, isOwn), Bool.random(using: &random) { world.delete(photo.key, on: device); did = "deletes my \(photo.id)" }
            case 26: if isMine { did = try world.backUpOrRestore(device) ? "restores the backup" : "makes a backup" }
            case 27: if isMine { did = try world.breakOrMendList(device) ? "list can't be read" : "list as before" }
            case 28: if isMine { try world.pass(device, closesBeforeLook: true); did = "closed after reading" }
            case 29: if isMine { device.isOff.toggle(); did = "guests switched \(device.isOff ? "off" : "on")" }
            case 30:
                // The photo is replaced, or goes to another chapter, and all of that comes in one read.
                if !isMine, device.isOnline, var photo = somePhoto(), photo.id != "h0", isOwn(photo) {
                    if Bool.random(using: &random) {
                        try world.pass(device)
                        world.delete(photo.key, on: device)
                        try world.pass(device)
                        world.addPhoto(photo.id, trip: photo.string("tripID")!, on: device)
                        did = "\(photo.id) taken back and shared again"
                    } else if let trip = some(.trip) {
                        photo["tripID"] = .reference(trip.id); photo["updatedAt"] = .date(now); photo["updatedBy"] = .string(alias)
                        device.library.write(photo)
                        did = "\(photo.id) to \(trip.id)"
                    }
                    try world.pass(device)
                }
            default: try world.quit(device); did = "relaunch"
            }
            if !did.isEmpty { world.log.append("\(step) \(isMine ? "me\(device === world.mine[0] ? 1 : 2)" : device.account): \(did)") }
            for other in world.devices where Int.random(in: 0..<3, using: &random) == 0 { try world.pass(other); world.log.append("   pass \(other.account == World.me ? "me\(other === world.mine[0] ? 1 : 2)" : other.account)") }
        }
        try world.settle()
        return world
    }

    func testNobodyGetsOrLosesAnything() throws {
        let environment = ProcessInfo.processInfo.environment
        let from = environment["SEED"].flatMap { UInt64($0) } ?? 1, count = environment["RUNS"].flatMap { UInt64($0) } ?? 12
        let isAlone = environment["ALONE"] != nil
        var sent = 0
        for seed in from..<(from + count) {
            let world = try Self.run(seed: seed, placesAreSecret: environment["SECRET"] != nil, isAlone: environment["ALONE"] != nil)
            sent += world.sent
            if environment["LOG"] != nil { print(world.log.joined(separator: "\n")) }
            if environment["RUNS"] != nil {
                for line in world.leaks.map({ "LEAK " + $0 }) + world.losses.map({ "LOSS " + $0 }) { print("OUT seed \(seed) \(line)") }
                continue
            }
            XCTAssertEqual(world.leaks, [], "seed \(seed)")
            XCTAssertEqual(world.losses, [], "seed \(seed)")
        }
        XCTAssertGreaterThan(sent, Int(count) * (isAlone ? 20 : 60), "hardly anything is shared")
    }
}
