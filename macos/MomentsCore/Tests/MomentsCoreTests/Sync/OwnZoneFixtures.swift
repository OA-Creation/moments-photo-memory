import Foundation
@testable import MomentsCore

/// A synthetic library as one person's device holds it once sharing is on:
/// their own photos with everything on them, and the other person's shared
/// photos with everything on those, mixed the ways sharing mixes them (her
/// photos joined into his trips, words of each on the other's photos,
/// replies across, places both use). No real names, places or dates.
struct OwnZoneLibrary {
    /// Which side of the share the device is on.
    enum Side { case inviter, participant }

    var records: [SyncRecord] = []
    /// The other person's trips on this device (none on the inviter's).
    var othersTrips = Set<String>()

    static let me: String = SyncAccountMap.localAlias
    static let other: String = SyncFixtures.partnerAccount

    /// `photos` of this person's and `otherPhotos` of the other person's.
    /// Counts of everything else scale with them, roughly as a library
    /// with a few years of trips and some writing looks; `richness`
    /// multiplies the words, tags, chapter rows and favorites per photo
    /// (5 gives about three own-zone records per photo, the plan's estimate
    /// for a real library). A few records are odd on purpose: photos of an
    /// account neither person has, words whose photo is not on the device,
    /// and one long chain of replies.
    static func make(side: Side, photos: Int, otherPhotos: Int, seed: UInt64, richness: Int = 1) -> OwnZoneLibrary {
        var random = OwnZoneRandom(seed: seed)
        var library = OwnZoneLibrary()
        var out: [SyncRecord] = []
        out.reserveCapacity((photos + otherPhotos) * (1 + richness))
        let stamp: Date = SyncFixtures.t0

        // Places: cities with areas with spots.
        var spots: [String] = []
        let cities: Int = max(2, (photos + otherPhotos) / 2_000)
        for city in 0..<cities {
            out.append(SyncFixtures.place("pc\(city)", name: "Synthetic city \(city)"))
            for area in 0..<3 {
                let areaID = "pa\(city)-\(area)"
                out.append(SyncFixtures.place(areaID, name: "Synthetic area \(city)-\(area)", parent: "pc\(city)"))
                for spot in 0..<4 {
                    let spotID = "ps\(city)-\(area)-\(spot)"
                    out.append(SyncFixtures.place(spotID, name: "Synthetic spot \(city)-\(area)-\(spot)", parent: areaID))
                    spots.append(spotID)
                }
            }
        }
        // Trips: this person's, and on the participant's side the other
        // person's shared trips.
        let myTrips: [String] = (0..<max(1, photos / 80)).map { (index: Int) -> String in "tm\(index)" }
        let otherTrips: [String] = side == .participant ? (0..<max(1, otherPhotos / 80)).map { (index: Int) -> String in "to\(index)" } : []
        for id in myTrips + otherTrips { out.append(SyncFixtures.trip(id)) }
        library.othersTrips = Set(otherTrips)
        // Trips the other person's photos sit in: theirs on the participant's
        // side, a few of this person's shared ones on the inviter's.
        let sharedOfMine: [String] = Array(myTrips.prefix(max(1, myTrips.count / 5)))
        let othersPhotoTrips: [String] = side == .participant ? otherTrips : sharedOfMine

        var myPhotoIDs: [String] = []
        var otherPhotoIDs: [String] = []
        for index in 0..<photos {
            // A few of a participant's photos are joined into his trips.
            let joined: Bool = side == .participant && !otherTrips.isEmpty && random.chance(0.03)
            let trip: String = joined ? random.pick(otherTrips) : random.pick(myTrips)
            var photo: SyncRecord = SyncFixtures.media("m\(index)", trip: trip, place: random.chance(0.8) ? random.pick(spots) : nil)
            photo["ownerAccountID"] = random.chance(0.5) ? .string(me) : nil
            if random.chance(0.01) { photo["ownerAccountID"] = .string("_unknownSyntheticAccount") }
            out.append(photo)
            myPhotoIDs.append(photo.id)
        }
        for index in 0..<otherPhotos {
            var photo: SyncRecord = SyncFixtures.media("o\(index)", trip: random.pick(othersPhotoTrips), place: random.chance(0.8) ? random.pick(spots) : nil)
            photo["ownerAccountID"] = .string(other)
            out.append(photo)
            otherPhotoIDs.append(photo.id)
        }
        // Previews: the other person's shared photos have them, and some of
        // this person's (those in shared trips).
        for id in otherPhotoIDs + myPhotoIDs.prefix(photos / 5) {
            out.append(SyncRecord(type: .previewAsset, id: "pv-" + id, fields: [
                "mediaID": .reference(id),
                "preview": .asset(SyncAssetRef(sha256: "0" + id, byteCount: 400_000, pixelWidth: 2048, pixelHeight: 1536)),
                "updatedAt": .date(stamp)
            ]))
        }
        let allPhotos: [String] = myPhotoIDs + otherPhotoIDs
        func anyPhoto() -> String {
            random.chance(0.8) || otherPhotoIDs.isEmpty ? random.pick(myPhotoIDs) : random.pick(otherPhotoIDs)
        }
        func author() -> String { random.chance(0.75) ? me : other }

        // Words.
        var memories: [String] = []
        for index in 0..<max(1, allPhotos.count * richness / 8) {
            let id = "mem\(index)"
            // Now and then the photo is not on this device.
            let media: String = random.chance(0.01) ? "missing-\(index)" : anyPhoto()
            out.append(SyncFixtures.memory(id, media: media, text: "synthetic words \(index)", author: author()))
            memories.append(id)
        }
        var comments: [String] = []
        for index in 0..<max(1, memories.count / 5) {
            let parent: String? = !comments.isEmpty && random.chance(0.3) ? random.pick(comments) : nil
            let id = "c\(index)"
            out.append(SyncFixtures.comment(id, memory: random.pick(memories), parent: parent, text: "synthetic comment", author: author()))
            comments.append(id)
        }
        // A long conversation under one memory.
        let talkedAbout: String = random.pick(memories)
        for index in 0..<15 {
            let id = "chain\(index)"
            out.append(SyncFixtures.comment(id, memory: talkedAbout, parent: index == 0 ? nil : "chain\(index - 1)", text: "synthetic reply", author: author()))
            comments.append(id)
        }
        var notes: [String] = []
        for index in 0..<max(1, allPhotos.count * richness / 50) {
            let id = "pn\(index)"
            out.append(SyncRecord(type: .photoNote, id: id, fields: [
                "mediaID": .reference(anyPhoto()), "authorAccountID": .string(author()),
                "text": .string("synthetic note"), "createdAt": .date(stamp), "updatedAt": .date(stamp)
            ]))
            notes.append(id)
        }
        var placeNotes: [String] = []
        for index in 0..<max(1, spots.count / 4) {
            let id = "pln\(index)"
            var note = SyncRecord(type: .placeNote, id: id, fields: [
                "placeKey": .string("synthetic spot \(index)"), "placeName": .string("Synthetic spot \(index)"),
                "text": .string("synthetic place words"), "authorAccountID": .string(author()), "updatedAt": .date(stamp)
            ])
            if random.chance(0.5) { note["sourceNoteID"] = .reference(random.pick(notes)) }
            out.append(note)
            placeNotes.append(id)
        }
        var dayWords: [String] = []
        for index in 0..<max(1, myTrips.count / 2) {
            let id = "cm\(index)"
            let onTrip: Bool = random.chance(0.5)
            let scopeKey: String = onTrip ? random.pick(myTrips + otherTrips) : "2023-11-\(10 + index % 18)"
            out.append(SyncRecord(type: .collectionMemory, id: id, fields: [
                "scopeRaw": .string(onTrip ? "trip" : "day"), "scopeKey": .string(scopeKey),
                "text": .string("synthetic day words"), "authorAccountID": .string(author()),
                "createdAt": .date(stamp), "updatedAt": .date(stamp)
            ]))
            dayWords.append(id)
        }
        let written: [String] = memories + notes + placeNotes + dayWords + comments
        for index in 0..<max(1, memories.count / 20) {
            out.append(SyncRecord(type: .memoryRevision, id: "rev\(index)", fields: [
                "memoryID": .reference(random.pick(written)), "text": .string("earlier words"),
                "editedBy": .string(author()), "editedAt": .date(stamp), "baseRevision": .int(1), "reason": .string("conflict")
            ]))
        }
        // Choices and links.
        var favorited = Set<String>()
        for _ in 0..<max(1, allPhotos.count * richness / 20) {
            let account: String = author()
            let record: SyncRecord = SyncFixtures.favorite(media: anyPhoto(), account: account, on: true)
            guard favorited.insert(record.id).inserted else { continue }
            out.append(record)
        }
        let tags: [String] = (0..<max(2, allPhotos.count / 250)).map { (index: Int) -> String in "tag\(index)" }
        for id in tags { out.append(SyncFixtures.tag(id, name: "synthetic \(id)")) }
        var tagged = Set<String>()
        for _ in 0..<max(1, allPhotos.count * richness / 5) {
            let record: SyncRecord = SyncFixtures.mediaTag(media: anyPhoto(), tag: random.pick(tags))
            guard tagged.insert(record.id).inserted else { continue }
            out.append(record)
        }
        var groups: [String] = []
        for index in 0..<max(2, allPhotos.count / 500) {
            let id = "g\(index)"
            out.append(SyncRecord(type: .userGroup, id: id, fields: [
                "name": .string("Synthetic chapter \(index)"), "kindRaw": .string("chapter"), "rulesData": .data(Data()),
                "ownerAccountID": .string(random.chance(0.7) ? me : other), "createdAt": .date(stamp), "updatedAt": .date(stamp)
            ]))
            groups.append(id)
        }
        for index in 0..<max(1, allPhotos.count * richness / 10) {
            out.append(SyncRecord(type: .userGroupItem, id: "gi\(index)", fields: [
                "groupID": .reference(random.pick(groups)), "mediaID": .reference(anyPhoto()),
                "addedBy": .string(author()), "excluded": .bool(false), "addedAt": .date(stamp)
            ]))
        }
        for index in 0..<max(1, allPhotos.count / 100) {
            let account: String = author()
            let perPhoto: Bool = random.chance(0.7)
            var override = SyncRecord(type: .placeOverride, id: "po\(index):\(account)", fields: [
                "placeID": .reference(random.pick(spots)), "accountID": .string(account),
                "nameOverride": .string("my name for it"), "updatedAt": .date(stamp)
            ])
            if perPhoto { override["mediaID"] = .reference(anyPhoto()) }
            out.append(override)
        }
        library.records = out
        return library
    }
}

/// A small deterministic generator, the same on every platform.
struct OwnZoneRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value: UInt64 = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    mutating func chance(_ probability: Double) -> Bool {
        Double(next() % 1_000_000) / 1_000_000 < probability
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[Int(next() % UInt64(items.count))]
    }
}
