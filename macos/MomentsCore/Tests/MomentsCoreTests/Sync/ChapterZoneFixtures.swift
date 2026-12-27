import Foundation
@testable import MomentsCore

/// iCloud for chapters, in memory: one owner with several devices, and
/// friends who can write whatever they like into a zone.
final class ChapterServer: @unchecked Sendable {
    struct Stored { var record: ChapterZoneRecord; var tag: Int }
    enum Fault { case none, refuse, lostAnswer }
    private let lock = NSLock()
    private var zones: [String: [String: Stored]] = [:]
    private var nextTag = 1
    private(set) var everySave: [ChapterZoneWrite] = []

    func locked<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }
    var names: [String] { locked { zones.keys.sorted() } }
    func make(_ zone: String) { locked { if zones[zone] == nil { zones[zone] = [:] } } }
    func remove(_ zone: String) { locked { zones[zone] = nil } }
    func records(_ zone: String) -> [ChapterZoneRecord]? { locked { zones[zone]?.values.map(\.record) } }

    func save(_ writes: [ChapterZoneWrite], in zone: String) throws {
        try locked {
            guard var there = zones[zone] else { throw CocoaError(.fileNoSuchFile) }
            var touched = Set<String>()
            for write in writes {
                switch write {
                case .save(let name, let type, let fields, _, let system):
                    guard ChapterAllowList.fields[type] != nil, touched.insert(name).inserted, there[name].map({ Data(String($0.tag).utf8) }) == system else { throw CocoaError(.fileWriteFileExists) }
                    nextTag += 1
                    let made = there[name]?.record.isMadeByMe ?? true
                    there[name] = Stored(record: ChapterZoneRecord(
                        name: name, type: type, fields: fields, isMadeByMe: made, isLastChangedByMe: true, systemFields: Data(String(nextTag).utf8)
                    ), tag: nextTag)
                case .delete(let name):
                    // As iCloud does it: whatever is there by now.
                    there[name] = nil
                }
            }
            zones[zone] = there
            everySave += writes
        }
    }

    func friendWrites(_ name: String, _ type: SyncRecordType?, _ fields: [String: SyncValue], in zone: String) {
        locked {
            nextTag += 1
            let made = zones[zone]?[name]?.record.isMadeByMe ?? false
            zones[zone]?[name] = Stored(record: ChapterZoneRecord(
                name: name, type: type, fields: fields, isMadeByMe: made, isLastChangedByMe: false, systemFields: Data(String(nextTag).utf8)
            ), tag: nextTag)
        }
    }

    func friendDeletes(_ name: String, in zone: String) { locked { zones[zone]?[name] = nil } }

    /// What a friend's app shows of the owner: photos with a picture, and words.
    func shown(in zone: String) -> Set<String> {
        let mine = (records(zone) ?? []).filter { $0.isMadeByMe && $0.isLastChangedByMe && $0.mark == nil }
        let photos = Set(mine.filter { $0.type == .mediaItem }.map(\.name))
        return Set(mine.compactMap { record in
            switch record.type {
            case .previewAsset: return record.fields["mediaID"]?.stringValue.flatMap { photos.contains($0) ? $0 : nil }
            case .memory, .collectionMemory: return record.fields["text"]?.stringValue
            default: return nil
            }
        })
    }
}

/// One device of the owner: its library, its writer and its connection.
final class ChapterDevice: ChapterZoneCloud, ChapterLibrary, @unchecked Sendable {
    let server: ChapterServer
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("chapter-\(UUID().uuidString)")
    var library: [SyncRecordKey: SyncRecord] = [:]
    let ownZone: ChapterOwnZone
    /// The own zone as this device last saw it.
    var synced: [SyncRecordKey: SyncRecord] = [:]
    /// Deleted by hand here, and not back since.
    var deletedChapters = Set<String>()
    /// Chapters that go from here on go by merging, undoing or a restore.
    var forgetsDeletions = false
    var isOnline = true
    var readsOwnZone = true
    /// Whether this device's changes reach its person's own zone.
    var sendsOwnZone = true
    var hasPreviews = true
    var fault = ChapterServer.Fault.none
    /// How many more saves arrive before the connection is lost.
    var savesLeft = Int.max
    var refusesPictures = false
    let writing = UnfinishedWords()
    /// Something that happens while the writer waits: see ``Moment``.
    enum Moment { case zoneNames, library, save }
    /// How many saves go before `meanwhile[.save]`: it can fall before each kind
    /// of write, as when the system suspends the app there.
    var savesBeforePause = 0
    var meanwhile: [Moment: () async throws -> Void] = [:]
    lazy var writer = makeWriter()

    init(_ server: ChapterServer, _ ownZone: ChapterOwnZone) { self.server = server; self.ownZone = ownZone }
    deinit { try? FileManager.default.removeItem(at: folder) }

    func makeWriter() -> ChapterShareWriter { ChapterShareWriter(accountFolder: folder, cloud: self, library: self, isEnabled: { true }) }
    /// The app is killed and opened again.
    func restart() { writer = makeWriter() }

    private func connect() throws { if !isOnline { throw URLError(.notConnectedToInternet) } }
    private func pause(_ moment: Moment) async throws { try await meanwhile.removeValue(forKey: moment)?() }
    func zoneNames() async throws -> [String] { try connect(); let names = server.names; try await pause(.zoneNames); return names }
    func create(zone: String) async throws {
        guard isOnline else { throw ChapterZoneNotMade() }
        server.make(zone)
        if fault == .lostAnswer { throw URLError(.networkConnectionLost) }
    }
    func delete(zone: String) async throws { try connect(); server.remove(zone) }
    func readAll(zone: String) async throws -> [ChapterZoneRecord]? { try connect(); return server.records(zone) }
    func save(_ writes: [ChapterZoneWrite], in zone: String) async throws {
        try connect()
        if savesBeforePause == 0 { try await pause(.save) } else { savesBeforePause -= 1 }
        let hasPicture = writes.contains { if case .save(_, .previewAsset, _, _, _) = $0 { true } else { false } }
        if fault == .refuse || savesLeft == 0 || (refusesPictures && hasPicture) { throw URLError(.timedOut) }
        savesLeft -= 1
        try server.save(writes, in: zone)
        if fault == .lostAnswer { throw URLError(.networkConnectionLost) }
    }
    func copy() async throws -> ChapterLibraryCopy? {
        guard readsOwnZone else { return nil }
        ownZone.sync(self)
        let copy = ChapterLibraryCopy(
            records: Array(library.values), notYet: Set(library.keys.filter { library[$0] != synced[$0] || writing.holds($0) }),
            stillInOwnZone: synced.values.filter { library[$0.key] != $0 }, deletedChapters: deletedChapters
        )
        try await pause(.library)
        return copy
    }
    func preview(photoID: String) async -> SyncAssetRef? {
        hasPreviews ? SyncAssetRef(sha256: "sha-\(photoID)", byteCount: 1, pixelWidth: 1, pixelHeight: 1) : nil
    }
}

/// The owner's own zone. What arrives last wins, whatever its time says.
final class ChapterOwnZone: @unchecked Sendable {
    private var records: [SyncRecordKey: SyncRecord] = [:]

    /// Reads to the end, and sends before that unless the device can't. What
    /// it changed and could not send stays as it is there.
    func sync(_ device: ChapterDevice) {
        let changed = Set(device.library.keys).union(device.synced.keys).filter { device.library[$0] != device.synced[$0] }
        if device.sendsOwnZone { for key in changed { records[key] = device.library[key] } }
        let kept = device.sendsOwnZone ? [] : changed
        let deleted = changed.filter { $0.type == .trip && device.library[$0] == nil }.map(\.id)
        device.library = records.filter { !kept.contains($0.key) }.merging(device.library.filter { kept.contains($0.key) }) { _, mine in mine }
        device.synced = records
        if !device.forgetsDeletions { device.deletedChapters.formUnion(deleted) }
        device.deletedChapters = device.deletedChapters.filter { device.library[SyncRecordKey(.trip, $0)] == nil }
    }
}

enum ChapterRecords {
    static let me = SyncAccountMap.localAlias
    static func trip(_ id: String, at: Date) -> SyncRecord {
        var record = SyncRecord(type: .trip, id: id)
        record.set("name", "auto \(id)")
        record.set("updatedAt", at)
        return record
    }
    static func photo(_ id: String, trip: String?, owner: String? = me, at: Date) -> SyncRecord {
        var record = SyncRecord(type: .mediaItem, id: id)
        record.setReference("tripID", trip)
        record.set("ownerAccountID", owner)
        record.set("captureDate", at)
        record.set("latitude", 1.25)
        record.set("longitude", 2.5)
        record.set("updatedAt", at)
        return record
    }
    static func words(_ id: String, _ text: String, photo: String, author: String? = me, at: Date) -> SyncRecord {
        var record = SyncRecord(type: .memory, id: id)
        record.setReference("mediaID", photo)
        record.set("text", text)
        record.set("authorAccountID", author)
        record.set("updatedAt", at)
        return record
    }
    static func chapterWords(_ id: String, _ text: String, scope: String = "trip", key: String, source: String? = nil, at: Date) -> SyncRecord {
        var record = SyncRecord(type: .collectionMemory, id: id)
        record.set("scopeRaw", scope)
        record.set("scopeKey", key)
        record.set("text", text)
        record.set("authorAccountID", me)
        record.setReference("sourceNoteID", source)
        record.set("updatedAt", at)
        return record
    }
}
