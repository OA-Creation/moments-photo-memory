// high-risk: sharing: takes what an ended share of somebody else's brought out of the library
import Foundation

/// What one ended zone of somebody else's brought, and what of it goes.
///
/// Pictures, chapters and words of the other person go. Everything this person
/// wrote stays, on a photo that goes without the photo, and is on it again if
/// it returns. In doubt a record stays.
public struct EndedHostZone: Sendable {
    public let id: String
    /// What this device knows of the zone.
    var keys: Set<SyncRecordKey>
    /// Its chapters, also when what the zone held is no longer known.
    var tripIDs: Set<String>
    /// What any other zone holds. Never deleted: that zone would take it for
    /// a deletion made here, and send it.
    var heldElsewhere: Set<SyncRecordKey>
    /// Everyone whose guest this person is or was.
    var hosts: Set<String>

    /// `mineAgain`: photos this person imported too, which the other person's
    /// zone had made the other person's.
    public struct Leaving: Equatable, Sendable {
        public var records = Set<SyncRecordKey>()
        public var mineAgain = Set<SyncRecordKey>()
    }

    /// `originals`: photos with an original on this device. `day`: the day a
    /// photo counts for, which the person may have corrected.
    public func leaving(
        _ library: [SyncRecord], originals: Set<String>, day: (SyncRecord) -> String? = { $0.string("localDayKey") }
    ) -> Leaving {
        var leaving = Leaving()
        var stayingPhotos: [SyncRecord] = []
        for photo in library where photo.type == .mediaItem {
            let isTheirs: Bool = photo.string("ownerAccountID").map(hosts.contains) ?? false
            let cameHere: Bool = keys.contains(photo.key) || photo.string("tripID").map(tripIDs.contains) ?? false
            guard isTheirs, cameHere, !heldElsewhere.contains(photo.key) else {
                stayingPhotos.append(photo)
                continue
            }
            if originals.contains(photo.id) {
                leaving.mineAgain.insert(photo.key)
                stayingPhotos.append(photo)
            } else {
                leaving.records.insert(photo.key)
            }
        }
        let tripsInUse = Set(stayingPhotos.compactMap { $0.string("tripID") })
        for trip in library where trip.type == .trip && !tripsInUse.contains(trip.id) {
            guard keys.contains(trip.key) || tripIDs.contains(trip.id), !heldElsewhere.contains(trip.key) else { continue }
            leaving.records.insert(trip.key)
        }
        addWhatRests(on: leaving.records, in: library, to: &leaving.records)
        addWhatRestsOnNothing(library, stayingPhotos, days: Set(stayingPhotos.compactMap(day)), to: &leaving.records)
        return leaving
    }

    private func addWhatRests(on gone: Set<SyncRecordKey>, in library: [SyncRecord], to leaving: inout Set<SyncRecordKey>) {
        var resting: [SyncRecordKey: [SyncRecord]] = [:]
        for record in library {
            for key in Self.restsOn(record) { resting[key, default: []].append(record) }
        }
        var next = Array(gone), seen = gone
        while let key = next.popLast() {
            for record in resting[key] ?? [] where !heldElsewhere.contains(record.key) && seen.insert(record.key).inserted {
                // The library deletes a memory's earlier versions with it.
                if record.type == .memory, resting[record.key]?.contains(where: { heldElsewhere.contains($0.key) }) == true { continue }
                if Self.choices.contains(record.type) || !isMine(record) { leaving.insert(record.key) }
                // Also under this person's words, which stay.
                next.append(record.key)
            }
        }
    }

    /// The other person's voice memories go wherever they are, their words
    /// about a day or a place unless a photo of it stays.
    private func addWhatRestsOnNothing(
        _ library: [SyncRecord], _ photos: [SyncRecord], days: Set<String>, to leaving: inout Set<SyncRecordKey>
    ) {
        let places = Dictionary(library.filter { $0.type == .place }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var names = Set(library.filter { $0.type == .placeOverride && !leaving.contains($0.key) }
            .compactMap { $0.string("nameOverride").map(SharingScopeResolver.placeNoteKey) })
        var ids = photos.compactMap { $0.string("placeID") }, seen = Set<String>()
        while let id = ids.popLast() {
            guard seen.insert(id).inserted, let place = places[id] else { continue }
            if let name = place.string("name") { names.insert(SharingScopeResolver.placeNoteKey(name)) }
            if let parent = place.string("parentID") { ids.append(parent) }
        }
        for record in library where keys.contains(record.key) && !heldElsewhere.contains(record.key) && !isMine(record) {
            switch record.type {
            case .voiceMemory: leaving.insert(record.key)
            case .placeNote where record.string("placeKey").map(names.contains) == false: leaving.insert(record.key)
            case .collectionMemory where record.string("scopeRaw") == "day" && record.string("scopeKey").map(days.contains) == false:
                leaving.insert(record.key)
            default: break
            }
        }
    }

    /// Photos whose files here nothing needs any more. By what the zone held,
    /// so that a second run finds those a first one left behind.
    public func photosWithoutRow(_ remaining: Set<String>) -> Set<String> { ids(.mediaItem, without: remaining) }
    public func voicesWithoutRow(_ remaining: Set<String>) -> Set<String> { ids(.voiceMemory, without: remaining) }

    private func ids(_ type: SyncRecordType, without remaining: Set<String>) -> Set<String> {
        Set(keys.filter { $0.type == type && !heldElsewhere.contains($0) }.map(\.id)).subtracting(remaining)
    }

    /// Marks on a photo that say nothing without it.
    private static let choices: Set<SyncRecordType> = [.favorite, .mediaTag, .placeOverride, .userGroupItem, .memoryStamp, .faceObservation]

    private static func restsOn(_ record: SyncRecord) -> [SyncRecordKey] {
        var rests = GuestZoneView.restsOn(record)
        if record.type == .collectionMemory, let id = record.string("scopeKey") {
            if record.string("scopeRaw") == "trip" { rests.append(SyncRecordKey(.trip, id)) }
            if record.string("scopeRaw") == "photo" { rests.append(SyncRecordKey(.mediaItem, id)) }
        }
        return rests
    }

    /// Only what surely is a host's is not. Without a name it counts as this
    /// person's.
    private func isMine(_ record: SyncRecord) -> Bool {
        let account: String?
        switch record.type.spec.ownership {
        case .authored(let field), .perAccount(let field): account = record.string(field)
        case .shared, .appendOnly: account = record.editor
        }
        return account.map { !hosts.contains($0) } ?? true
    }
}

extension GuestInvitations {
    /// Clears the library of what zones brought that ended, or that this
    /// person left. **Only while no engine runs:** one could bring a photo
    /// between the look at what it holds and the deletion. The engines made
    /// next know what is on disk, and nothing else.
    ///
    /// `remove` works on the library and its files, and may be asked again for
    /// the same zone: the app may end after any step. What can't be read or
    /// saved now leaves everything as it is until the next time. False then.
    @discardableResult
    public func clearEnded(remove: (EndedHostZone) throws -> Void) -> Bool {
        guard let account = account() else { return false }
        do {
            var index = try GuestZoneIndex.load(accountFolder: account.folder)
            for (id, host) in index.hosts where host.endedAt != nil && host.clearedAt != nil {
                try? Self.deleteFolder(id, in: account)
            }
            let ended: [String] = index.hosts.filter { $0.value.endedAt != nil && $0.value.clearedAt == nil }.keys.sorted()
            guard !ended.isEmpty else { return true }
            // Their chapters are known without the folder from here on.
            try GuestZoneIndex.keepChapters(accountFolder: account.folder)
            index = try GuestZoneIndex.load(accountFolder: account.folder)
            var isDone = true
            for id in ended {
                guard !busy.contains("from-" + id), var host = index.hosts[id] else {
                    isDone = false
                    continue
                }
                do {
                    try remove(try Self.endedZone(id, host, index, in: account))
                    host.clearedAt = now()
                    index.hosts[id] = host
                    try index.save(accountFolder: account.folder)
                    // If this fails, the next time; until then the folder counts for nothing.
                    try? Self.deleteFolder(id, in: account)
                } catch {
                    index = try GuestZoneIndex.load(accountFolder: account.folder)
                    isDone = false
                }
            }
            return isDone
        } catch { return false }
    }

    private static func endedZone(
        _ id: String, _ host: GuestZoneIndex.Host, _ index: GuestZoneIndex, in account: Account
    ) throws -> EndedHostZone {
        func path(_ id: String) -> String {
            GuestZone.engineFolder(accountFolder: account.folder, id: id, owned: false).resolvingSymlinksInPath().path
        }
        let here = path(id)
        let cleared = Set(index.hosts.filter { $0.value.endedAt != nil && $0.value.clearedAt != nil }.map { path($0.key) })
        let inUse = Set(index.hosts.filter { $0.value.endedAt == nil }.map { path($0.key) })
        var keys = Set<SyncRecordKey>(), held = Set<SyncRecordKey>(), read = Set<String>()
        for folder in try engineFolders(in: account.folder) {
            let path = folder.resolvingSymlinksInPath().path
            guard !cleared.contains(path) else { continue }
            let state = try SyncStateStore(folder: folder)
            let found = try state.everyBaseKey()
            if path == here {
                keys = found
                continue
            }
            // Restored from a backup and not read again: what is missing in
            // the library then counts as deleted by hand.
            guard !state.isCatchingUpAfterRestore else { throw PeopleSharingProblem.notReady }
            if !found.isEmpty { read.insert(path) }
            held.formUnion(found)
        }
        // One that was not read yet may hold the same photos.
        guard inUse.isSubset(of: read) else { throw PeopleSharingProblem.notReady }
        return EndedHostZone(id: id, keys: keys, tripIDs: host.tripIDs ?? [], heldElsewhere: held, hosts: index.everyHost)
    }

    /// Every folder of the account that says what some zone holds.
    private static func engineFolders(in folder: URL) throws -> [URL] {
        var folders: [URL] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() {
            let url = folder.appendingPathComponent(name, isDirectory: true)
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else { continue }
            if name == "bases" { folders.append(folder) } else { folders += try engineFolders(in: url) }
        }
        return folders
    }

    static func deleteFolder(_ id: String, in account: Account) throws {
        let folder = GuestZone.engineFolder(accountFolder: account.folder, id: id, owned: false).deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    /// An ended zone that is there after all is read whole again. What its
    /// folder still said would make what was cleared look deleted by hand.
    func startAnew(_ id: String, in account: Account) throws {
        guard try GuestZoneIndex.load(accountFolder: account.folder).hosts[id]?.endedAt != nil else { return }
        try GuestZoneIndex.keepChapters(accountFolder: account.folder)
        try Self.deleteFolder(id, in: account)
    }
}
