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
    /// This person's own guest zones that are closed. What a guest brought
    /// there stays, and its pictures with it, until the photo goes.
    public var closedOwnZones = Set<String>()

    /// `mineAgain`: photos this person imported too, which the other person's
    /// zone had made the other person's.
    public struct Leaving: Equatable, Sendable {
        public var records = Set<SyncRecordKey>()
        public var mineAgain = Set<SyncRecordKey>()
        /// Would go, but another zone holds it, or its versions. Once that
        /// one lets go of it, there is more to clear.
        public var waitsFor = Set<SyncRecordKey>()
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
            let isHeld: Bool = heldElsewhere.contains(photo.key)
            if isTheirs, cameHere, isHeld { leaving.waitsFor.insert(photo.key) }
            guard isTheirs, cameHere, !isHeld else {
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
            guard keys.contains(trip.key) || tripIDs.contains(trip.id) else { continue }
            leaving.take(trip.key, unlessIn: heldElsewhere)
        }
        addWhatRests(on: leaving.records, in: library, to: &leaving)
        addGroups(library, stayingPhotos: Set(stayingPhotos.map(\.id)), to: &leaving)
        addWhatRestsOnNothing(library, stayingPhotos, days: Set(stayingPhotos.compactMap(day)), to: &leaving)
        return leaving
    }

    private func addWhatRests(on gone: Set<SyncRecordKey>, in library: [SyncRecord], to leaving: inout Leaving) {
        var resting: [SyncRecordKey: [SyncRecord]] = [:]
        for record in library {
            for key in Self.restsOn(record) { resting[key, default: []].append(record) }
        }
        var next = Array(gone), seen = gone
        while let key = next.popLast() {
            for record in resting[key] ?? [] where seen.insert(record.key).inserted {
                let isTheirs: Bool = !isMine(record)
                if heldElsewhere.contains(record.key) {
                    if isTheirs { leaving.waitsFor.insert(record.key) }
                    continue
                }
                // The library deletes a memory's earlier versions with it.
                let heldVersions: [SyncRecordKey] = record.type != .memory ? [] :
                    (resting[record.key] ?? []).map(\.key).filter(heldElsewhere.contains)
                if !heldVersions.isEmpty {
                    if isTheirs { leaving.waitsFor.formUnion(heldVersions) }
                    continue
                }
                if isTheirs || Self.choices.contains(record.type) { leaving.records.insert(record.key) }
                // Also under this person's words, which stay.
                next.append(record.key)
            }
        }
    }

    /// Chapters and stacks the other person put together by hand, once no
    /// photo that stays is in them.
    private func addGroups(_ library: [SyncRecord], stayingPhotos: Set<String>, to leaving: inout Leaving) {
        var inUse = Set<String>(), touched = Set<String>()
        for item in library where item.type == .userGroupItem {
            guard let group = item.string("groupID") else { continue }
            if leaving.records.contains(item.key) { touched.insert(group) }
            else if item.string("mediaID").map(stayingPhotos.contains) == true { inUse.insert(group) }
        }
        var gone = Set<SyncRecordKey>()
        for group in library where group.type == .userGroup && !inUse.contains(group.id) {
            guard group.string("ownerAccountID").map(hosts.contains) == true, keys.contains(group.key) || touched.contains(group.id) else { continue }
            leaving.take(group.key, unlessIn: heldElsewhere)
            if leaving.records.contains(group.key) { gone.insert(group.key) }
        }
        addWhatRests(on: gone, in: library, to: &leaving)
    }

    /// The other person's voice memories go wherever they are, their words
    /// about a day or a place unless a photo of it stays.
    private func addWhatRestsOnNothing(
        _ library: [SyncRecord], _ photos: [SyncRecord], days: Set<String>, to leaving: inout Leaving
    ) {
        let places = Dictionary(library.filter { $0.type == .place }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var names = Set(library.filter { $0.type == .placeOverride && !leaving.records.contains($0.key) }
            .compactMap { $0.string("nameOverride").map(SharingScopeResolver.placeNoteKey) })
        var ids = photos.compactMap { $0.string("placeID") }, seen = Set<String>()
        while let id = ids.popLast() {
            guard seen.insert(id).inserted, let place = places[id] else { continue }
            if let name = place.string("name") { names.insert(SharingScopeResolver.placeNoteKey(name)) }
            if let parent = place.string("parentID") { ids.append(parent) }
        }
        for record in library where keys.contains(record.key) && !isMine(record) {
            switch record.type {
            case .voiceMemory: leaving.take(record.key, unlessIn: heldElsewhere)
            case .placeNote where record.string("placeKey").map(names.contains) == false:
                leaving.take(record.key, unlessIn: heldElsewhere)
            case .collectionMemory where record.string("scopeRaw") == "day" && record.string("scopeKey").map(days.contains) == false:
                leaving.take(record.key, unlessIn: heldElsewhere)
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

private extension EndedHostZone.Leaving {
    mutating func take(_ key: SyncRecordKey, unlessIn held: Set<SyncRecordKey>) {
        if held.contains(key) { waitsFor.insert(key) } else { records.insert(key) }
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
    /// saved now leaves everything as it is until the next time. False then,
    /// and while something waits for another zone (``EndedHostZone/Leaving/waitsFor``,
    /// which `remove` returns).
    @discardableResult
    public func clearEnded(remove: (EndedHostZone) throws -> Set<SyncRecordKey>) -> Bool {
        guard let account = account() else { return false }
        do {
            var index = try GuestZoneIndex.load(accountFolder: account.folder)
            for (id, host) in index.hosts where host.endedAt != nil && host.clearedAt != nil {
                try? Self.deleteFolder(id, in: account)
            }
            // Known without the folder from here on. At every start, also with
            // nothing ended: a backup may bring back a chapter they took out since.
            if !index.hosts.isEmpty { try GuestZoneIndex.keepChapters(accountFolder: account.folder) }
            index = try GuestZoneIndex.load(accountFolder: account.folder)
            let ended: [String] = index.hosts.filter { $0.value.endedAt != nil && $0.value.clearedAt == nil }.keys.sorted()
            guard !ended.isEmpty else { return true }
            var isDone = true
            for id in ended {
                guard !busy.contains("from-" + id), var host = index.hosts[id] else {
                    isDone = false
                    continue
                }
                do {
                    let zone: EndedHostZone = try Self.endedZone(id, host, index, in: account)
                    // Still held: nothing new to clear, and no need to read the library.
                    if let waits = host.waitsFor, !waits.isEmpty, waits.isSubset(of: zone.heldElsewhere) {
                        isDone = false
                        continue
                    }
                    let waits: Set<SyncRecordKey> = try remove(zone)
                    host.waitsFor = waits.isEmpty ? nil : waits
                    if waits.isEmpty { host.clearedAt = now() } else { isDone = false }
                    index.hosts[id] = host
                    try index.save(accountFolder: account.folder)
                    // If this fails, the next time; until then the folder counts for nothing.
                    if waits.isEmpty { try? Self.deleteFolder(id, in: account) }
                } catch {
                    index = try GuestZoneIndex.load(accountFolder: account.folder)
                    isDone = false
                }
            }
            return isDone
        } catch { return false }
    }

    /// This person's own guest zones that are over for good, so that pictures
    /// still waiting to be sent there are not needed. Not one that is only
    /// being stopped, whose ledger can't be read, or of another account.
    public func closedOwnZones() -> Set<String> {
        guard let account = account(), let rows = try? account.ledgers.all(),
              let index = try? GuestZoneIndex.load(accountFolder: account.folder) else { return [] }
        return Set(rows.compactMap { (id: String, ledger: GuestLedger?) -> String? in
            guard let ledger, ledger.closedAt != nil, ledger.ownerAccountID == account.accountID,
                  index.endings[id] == nil, !busy.contains(id) else { return nil }
            return id
        })
    }

    private static func endedZone(
        _ id: String, _ host: GuestZoneIndex.Host, _ index: GuestZoneIndex, in account: Account
    ) throws -> EndedHostZone {
        func path(_ id: String) -> String {
            GuestZone.engineFolder(accountFolder: account.folder, id: id, owned: false).resolvingSymlinksInPath().path
        }
        // One's own zones that no engine reads: closed ones, and links nobody used.
        var closed = Set<String>(), closedIDs = Set<String>(), read = Set<String>()
        let own: [String: GuestLedger?] = try account.ledgers.all()
        for (id, ledger) in own {
            let path = GuestZone.engineFolder(accountFolder: account.folder, id: id, owned: true).resolvingSymlinksInPath().path
            if ledger?.closedAt != nil {
                closed.insert(path)
                closedIDs.insert(id)
            }
            if ledger == nil || ledger?.guestAccountID != nil { read.insert(path) }
        }
        let here = path(id)
        // An ended zone sends no deletion, and one that comes back is read whole.
        let ended = Set(index.hosts.filter { $0.value.endedAt != nil }.map { path($0.key) })
        let inUse = Set(index.hosts.filter { $0.value.endedAt == nil }.map { path($0.key) })
        var keys = Set<SyncRecordKey>(), held = Set<SyncRecordKey>(), known = Set<String>()
        for folder in try engineFolders(in: account.folder) {
            let path = folder.resolvingSymlinksInPath().path
            guard path == here || !ended.union(closed).contains(path) else { continue }
            let state = try SyncStateStore(folder: folder)
            let found = try state.everyKeyHeld()
            if path == here {
                keys = found
                continue
            }
            // Restored from a backup and not read again: what is missing in
            // the library then counts as deleted by hand.
            if state.isCatchingUpAfterRestore {
                if folder.deletingLastPathComponent().lastPathComponent.hasPrefix("with-"), !read.contains(path) { continue }
                throw PeopleSharingProblem.notReady
            }
            if !found.isEmpty { known.insert(path) }
            held.formUnion(found)
        }
        // One that was not read yet may hold the same photos.
        guard inUse.isSubset(of: known) else { throw PeopleSharingProblem.notReady }
        // Nobody can say what came from here. Not called cleared: a backup may have brought it back.
        if keys.isEmpty, host.tripIDs?.isEmpty != false { throw PeopleSharingProblem.notReady }
        return EndedHostZone(
            id: id, keys: keys, tripIDs: host.tripIDs ?? [], heldElsewhere: held, hosts: index.everyHost, closedOwnZones: closedIDs)
    }

    /// Every folder of the account that says what some zone holds.
    private static func engineFolders(in folder: URL) throws -> [URL] {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        var folders: [URL] = SyncStateStore.isEngineFolder(names) ? [folder] : []
        for name in names where name != "bases" && name != "names" {
            let url = folder.appendingPathComponent(name, isDirectory: true)
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else { continue }
            folders += try engineFolders(in: url)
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
