// high-risk: the zone's device list: each device's entry and the sync format it writes, read before anything is sent
import Foundation

/// One device's entry in a zone's device list (``SyncSchema/deviceRecordType``).
/// Each device writes only its own entry, in every zone it syncs, and never
/// deletes one; the others read the list to decide which format to write
/// (``SyncFormatGate``).
public struct SyncDeviceRegistration: Equatable, Sendable, Codable {
    /// A random ID made once per install (``SyncDeviceIdentity``).
    public var deviceID: String
    /// `macOS` or `iOS`.
    public var platform: String
    /// The app's version and build, for diagnostics.
    public var appVersion: String
    /// The newest sync format this device reads.
    public var reads: Int
    /// The sync format it writes now.
    public var writes: Int
    /// When it last listed itself, which it does at least daily while in
    /// use. Read from the zone, it is the server's date of that save where
    /// known (``SyncDeviceRegistry/fetchedDevice(recordName:fields:systemFields:modifiedAt:)``).
    public var lastSeen: Date

    public init(deviceID: String, platform: String, appVersion: String, reads: Int, writes: Int, lastSeen: Date) {
        self.deviceID = deviceID
        self.platform = platform
        self.appVersion = appVersion
        self.reads = reads
        self.writes = writes
        self.lastSeen = SyncRecord.normalizedDate(lastSeen)
    }

    static let recordNamePrefix = "device-"

    /// Whether a record name is that of a device entry.
    public static func isEntryName(_ recordName: String) -> Bool {
        recordName.hasPrefix(recordNamePrefix)
    }

    /// The entry's record name: one per device, the same in every zone.
    public var recordName: String { Self.recordNamePrefix + deviceID }

    /// The record's fields (``SyncSchema/deviceFields``).
    public var fields: [String: SyncValue] {
        [
            "platform": .string(platform),
            "appVersion": .string(appVersion),
            "reads": .int(reads),
            "writes": .int(writes),
            "lastSeenAt": .date(lastSeen)
        ]
    }

    /// Reads an entry from the zone. Nil for anything that is not a whole,
    /// sensible entry, which is then ignored.
    public init?(recordName: String, fields: [String: SyncValue]) {
        guard recordName.hasPrefix(Self.recordNamePrefix) else { return nil }
        let id = String(recordName.dropFirst(Self.recordNamePrefix.count))
        guard !id.isEmpty,
              case .string(let platform)? = fields["platform"],
              case .string(let appVersion)? = fields["appVersion"],
              case .int(let reads)? = fields["reads"],
              case .int(let writes)? = fields["writes"],
              case .date(let lastSeen)? = fields["lastSeenAt"],
              reads > 0, writes > 0 else { return nil }
        self.init(deviceID: id, platform: platform, appVersion: appVersion, reads: reads, writes: writes, lastSeen: lastSeen)
    }

    /// Whether the device synced within `window` of `now`. One whose clock
    /// runs ahead counts as in use.
    public func isActive(now: Date, window: TimeInterval = SyncFormat.activeWindow) -> Bool {
        now.timeIntervalSince(lastSeen) < window
    }

    /// The platform this build runs on.
    public static var currentPlatform: String {
        #if os(iOS)
        return "iOS"
        #elseif os(macOS)
        return "macOS"
        #else
        return "other"
        #endif
    }
}

/// This install's device ID: random, made once, kept in a file the app
/// chooses. It says nothing about the device or its person.
///
/// The file is kept out of backups, so a phone restored from one, or a Mac
/// set up from a Time Machine copy, makes an ID of its own rather than
/// passing for the device the copy came from.
public enum SyncDeviceIdentity {
    /// The saved ID, or a new one when there is none. A file that is there
    /// but cannot be read throws rather than being replaced: a second ID for
    /// the same device would count as another device for 30 days. A file
    /// that reads but holds no ID is replaced.
    public static func load(file: URL) throws -> String {
        if FileManager.default.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            let saved = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if UUID(uuidString: saved) != nil { return saved }
        }
        let made = UUID().uuidString
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(made.utf8).write(to: file, options: .atomic)
        excludeFromBackups(file)
        return made
    }

    private static func excludeFromBackups(_ file: URL) {
        #if canImport(Darwin)
        var url = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        #endif
    }
}

/// What one device knows about the sync format of one zone: the zone's
/// device list, the newest format it has met, and its own entry. Kept in a
/// file next to the zone's other sync state.
///
/// Whatever talks to the server uses it in five places:
/// - every whole fetch of the zone reports back with ``fetchCompleted()``.
///   Besides it, when ``needsDeviceList``, every device entry in the zone
///   is fetched (a query of the entries alone will do) and reported with
///   ``deviceListFetched()``; when ``needsRefetch``, every record in the
///   zone is fetched again, from its beginning rather than from the saved
///   change token, and reported with ``fetchFromStartCompleted()``. A first
///   fetch with no change token at all is such a fetch and counts for both;
/// - every device entry fetched goes to
///   ``fetchedDevice(recordName:fields:systemFields:modifiedAt:)``;
/// - every library record fetched (or handed back by a conflict) is checked
///   with ``admits(_:)`` first. A record in a format this build cannot read
///   is refused: it is not applied, and the device stops syncing until it
///   is updated (``needsUpdate``). The change token may well move past it:
///   the registry remembers that it refused records, and the updated build
///   fetches them again (``needsRefetch``);
/// - nothing is sent unless ``maySend``; records leave stamped with
///   ``writeFormat(now:)``;
/// - this device's own entry is saved whenever ``registrationToSend(now:)``
///   returns one.
public final class SyncDeviceRegistry {
    /// Every field is optional when read, so a file written before a field
    /// was added still reads (the field takes its starting value).
    private struct Saved: Codable, Equatable {
        /// The zone's device list as last fetched, by device ID.
        var devices: [String: SyncDeviceRegistration] = [:]
        /// The newest format met in the zone: in a record's stamp or a
        /// device's entry, read or refused. Never goes down.
        var highestFormatSeen = 1
        /// This device's entry as the zone holds it after its last save.
        var ownEntry: SyncDeviceRegistration?
        /// The server's bookkeeping for that entry (CloudKit's archived
        /// system fields), quoted by the next save.
        var ownSystemFields: Data?
        /// Every device entry in the zone has been fetched since this file
        /// was started, so the device list is whole. A fetch from a change
        /// token only brings what changed since: entries met by a build from
        /// before device lists (which skipped them), or by a file since lost,
        /// would not come again.
        var deviceListWhole = false
        /// Records were refused for their format and have not been applied.
        var refusedRecords = false
        /// What the build that last read the whole zone understood
        /// (``SyncSchema/understanding(dailyCircles:coupleRituals:voiceMemories:)``).
        var understood: [String: String]?
        /// How far this build has got with reading again what it understands
        /// better: every record up to this name, in name order.
        var readAgain: ReadAgain?

        struct ReadAgain: Codable, Equatable {
            var understands: [String: String]
            var upTo: String
        }

        init() {}

        init(from decoder: Decoder) throws {
            let box = try decoder.container(keyedBy: CodingKeys.self)
            devices = try box.decodeIfPresent([String: SyncDeviceRegistration].self, forKey: .devices) ?? [:]
            highestFormatSeen = try box.decodeIfPresent(Int.self, forKey: .highestFormatSeen) ?? 1
            ownEntry = try box.decodeIfPresent(SyncDeviceRegistration.self, forKey: .ownEntry)
            ownSystemFields = try box.decodeIfPresent(Data.self, forKey: .ownSystemFields)
            deviceListWhole = try box.decodeIfPresent(Bool.self, forKey: .deviceListWhole) ?? false
            refusedRecords = try box.decodeIfPresent(Bool.self, forKey: .refusedRecords) ?? false
            understood = try box.decodeIfPresent([String: String].self, forKey: .understood)
            readAgain = try box.decodeIfPresent(ReadAgain.self, forKey: .readAgain)
        }
    }

    public let deviceID: String
    public let platform: String
    public let appVersion: String
    /// The newest format this build reads and writes.
    public let reads: Int
    /// The record name of this device's entry in the zone.
    public var ownRecordName: String { SyncDeviceRegistration.recordNamePrefix + deviceID }
    /// The oldest format this build can still write.
    public let oldestWritable: Int
    /// What this build reads of each record; nil leaves that unwatched.
    private let understands: [String: String]?
    private let file: URL
    private var saved: Saved
    private var dirty = false
    /// Whether a whole fetch has completed since this registry was made
    /// (the app makes one per launch).
    public private(set) var hasFetchedSinceLaunch = false

    public init(
        file: URL,
        deviceID: String,
        platform: String = SyncDeviceRegistration.currentPlatform,
        appVersion: String,
        reads: Int = SyncFormat.current,
        oldestWritable: Int = SyncFormat.oldestWritable,
        understands: [String: String]? = nil
    ) {
        self.file = file
        self.understands = understands
        self.deviceID = deviceID
        self.platform = platform
        self.appVersion = appVersion
        self.reads = reads
        self.oldestWritable = oldestWritable
        // No file, or one that cannot be read, starts afresh: the device then
        // fetches the zone from its start before it sends anything, which
        // brings back the device list and any newer format.
        var saved = (try? Data(contentsOf: file)).flatMap { try? Self.decoder.decode(Saved.self, from: $0) } ?? Saved()
        if let own = saved.ownEntry, own.deviceID != deviceID {
            // The file came with a copy of another device (a backup, say):
            // that device's entry is not this one's to update.
            saved.ownEntry = nil
            saved.ownSystemFields = nil
        }
        self.saved = saved
    }

    // MARK: Receiving

    /// A device entry fetched from the zone, this device's own included
    /// (the echo of its last save, whose bookkeeping is kept for the next).
    ///
    /// - Parameter modifiedAt: when the server saved the entry. Another
    ///   device counts as last seen then rather than at the date its own
    ///   clock wrote, so a clock far off neither holds the zone back for
    ///   long nor makes a device in use look gone.
    public func fetchedDevice(recordName: String, fields: [String: SyncValue], systemFields: Data?, modifiedAt: Date?) {
        guard var entry = SyncDeviceRegistration(recordName: recordName, fields: fields) else { return }
        if entry.deviceID != deviceID, let modifiedAt {
            entry.lastSeen = SyncRecord.normalizedDate(modifiedAt)
        }
        if saved.devices[entry.deviceID] != entry {
            saved.devices[entry.deviceID] = entry
            dirty = true
        }
        noteFormat(entry.writes)
        if entry.deviceID == deviceID {
            saved.ownEntry = entry
            saved.ownSystemFields = systemFields
            dirty = true
        }
    }

    /// Whether this build can read a library record from the zone, given
    /// in its wire spelling. A record in a newer format is refused, and
    /// from then on this device needs updating.
    public func admits(_ wireRecord: SyncRecord) -> Bool {
        admits(format: SyncFormat.format(of: wireRecord))
    }

    public func admits(format: Int) -> Bool {
        noteFormat(format)
        guard format <= reads else {
            if !saved.refusedRecords {
                saved.refusedRecords = true
                dirty = true
            }
            return false
        }
        return true
    }

    /// A whole fetch is done. Until one is, nothing goes out: the zone may
    /// have moved on to a format this build does not read while it was away.
    public func fetchCompleted() {
        hasFetchedSinceLaunch = true
    }

    /// Whether every device entry in the zone must be fetched before
    /// anything is sent: until that has happened once with this file (a
    /// first launch, a lost or unreadable file, the first launch after a
    /// build from before device lists). Never while this device needs
    /// updating: it sends nothing anyway.
    public var needsDeviceList: Bool {
        !needsUpdate && !saved.deviceListWhole
    }

    /// Records were refused for their format and wait to be fetched again
    /// by a build that reads them.
    public var hasRefusedRecords: Bool { saved.refusedRecords }

    /// Every device entry in the zone has been fetched.
    public func deviceListFetched() {
        guard !saved.deviceListWhole else { return }
        saved.deviceListWhole = true
        dirty = true
    }

    /// Whether every record in the zone must be fetched again, from its
    /// beginning: this device refused records it could not read, and this
    /// build reads them, or the build before skipped fields or types this one
    /// knows. Never while this device needs updating.
    public var needsRefetch: Bool {
        !needsUpdate && (saved.refusedRecords || understandsMore)
    }

    /// The zone was last read whole by a build that understood it otherwise.
    /// The engine's token has moved past what that build skipped.
    public var understandsMore: Bool {
        understands != nil && saved.understood != understands
    }

    /// Whether a record this device knows must be read again although it has
    /// not changed in the zone: the build before did not know all its fields.
    /// What a build from before this was noted knew is not certain, so then
    /// every type counts but the small pictures, whose fields never changed
    /// and which are by far the most to download.
    public func mustReadAgain(_ type: SyncRecordType, recordName: String) -> Bool {
        guard understandsMore, let now = understands?[type.rawValue] else { return false }
        if let done = saved.readAgain, done.understands == understands, recordName <= done.upTo { return false }
        guard let before = saved.understood else { return type != .previewAsset }
        return before[type.rawValue] != now
    }

    /// Every record up to `recordName`, in name order, was read again and is
    /// in the library: a pass that stops here goes on from there.
    public func didReadAgain(upTo recordName: String) {
        guard let understands else { return }
        saved.readAgain = .init(understands: understands, upTo: recordName)
        dirty = true
    }

    /// Every record in the zone has been fetched from its beginning: the
    /// device list is whole, and unless the fetch met a format this build
    /// cannot read, every record refused before has been applied.
    public func fetchFromStartCompleted() {
        fetchCompleted()
        deviceListFetched()
        guard !needsUpdate else { return }
        if understandsMore {
            saved.understood = understands
            saved.readAgain = nil
            dirty = true
        }
        guard saved.refusedRecords else { return }
        saved.refusedRecords = false
        dirty = true
    }

    /// A record a listing of the whole zone named, with its type and the
    /// format it says it was written in.
    public struct ListedRecord: Equatable, Sendable {
        public var recordName: String
        public var recordType: String
        public var format: Int

        public init(recordName: String, recordType: String, format: Int) {
            self.recordName = recordName
            self.recordType = recordType
            self.format = format
        }
    }

    /// How many records a listing of the whole zone missed that keep it
    /// from counting as a read from the zone's start
    /// (``fetchFromStartCompleted()``): `present` is every record name the
    /// listing named, `listed` those it could list, `failed` those it then
    /// could not read in full (one gone meanwhile does not count). A device
    /// entry always counts: the list must be whole. While refused records
    /// wait, so does a record written above format 1 (which every build
    /// reads), and one named but not listed, whose format is unknown. Any
    /// other record is left to the engine's fetches, as a library record
    /// always was.
    public func missedByListing(present: Set<String>, listed: [ListedRecord], failed: Set<String>) -> Int {
        let byName: [String: ListedRecord] = Dictionary(listed.map { ($0.recordName, $0) }, uniquingKeysWith: { (first: ListedRecord, _: ListedRecord) -> ListedRecord in first })
        var missed = 0
        for name in present where byName[name] == nil {
            if SyncDeviceRegistration.isEntryName(name) || saved.refusedRecords { missed += 1 }
        }
        for name in failed {
            guard let record = byName[name] else { continue }
            if record.recordType == SyncSchema.deviceRecordType || (saved.refusedRecords && record.format > 1) { missed += 1 }
        }
        return missed
    }

    private func noteFormat(_ format: Int) {
        guard format > saved.highestFormatSeen else { return }
        saved.highestFormatSeen = format
        dirty = true
    }

    // MARK: Deciding

    /// The zone's device list as this device knows it.
    public var devices: [SyncDeviceRegistration] {
        saved.devices.values.sorted { $0.deviceID < $1.deviceID }
    }

    public var highestFormatSeen: Int { saved.highestFormatSeen }

    public func decision(now: Date) -> SyncFormatDecision {
        SyncFormatGate.decide(
            reads: reads,
            oldestWritable: oldestWritable,
            ownDeviceID: deviceID,
            devices: devices,
            highestFormatSeen: saved.highestFormatSeen,
            now: now
        )
    }

    /// The newest format written in the zone, as far as this device knows.
    public var zoneFormat: Int {
        saved.devices.values.reduce(max(1, saved.highestFormatSeen)) { max($0, $1.writes) }
    }

    /// This device met a format it cannot read: it must be updated before
    /// it syncs again. What the person writes meanwhile waits here.
    public var needsUpdate: Bool {
        zoneFormat > reads
    }

    /// Whether anything may be sent now: the zone was fetched since launch,
    /// its device list is whole, nothing refused or skipped before waits to
    /// be fetched again, and this device reads every format met there.
    public var maySend: Bool {
        hasFetchedSinceLaunch && !needsUpdate && !needsDeviceList && !needsRefetch
    }

    /// The format to stamp on records sent now; nil while nothing may go out.
    public func writeFormat(now: Date) -> Int? {
        guard maySend else { return nil }
        return decision(now: now).writeFormat
    }

    // MARK: This device's entry

    /// This device's entry to save in the zone now, and the server's
    /// bookkeeping to quote; nil when the zone's copy is current or nothing
    /// may go out. It is due when the zone has none, when this build or the
    /// format it writes changed, and once a day while in use.
    public func registrationToSend(now: Date) -> (entry: SyncDeviceRegistration, systemFields: Data?)? {
        guard let writes = writeFormat(now: now) else { return nil }
        let entry = SyncDeviceRegistration(
            deviceID: deviceID, platform: platform, appVersion: appVersion,
            reads: reads, writes: writes, lastSeen: now
        )
        if let current = saved.ownEntry,
           current.platform == entry.platform, current.appVersion == entry.appVersion,
           current.reads == entry.reads, current.writes == entry.writes,
           now.timeIntervalSince(current.lastSeen) < SyncFormat.registrationRefresh {
            return nil
        }
        return (entry, saved.ownSystemFields)
    }

    /// The zone took this device's entry.
    public func didSendRegistration(_ entry: SyncDeviceRegistration, systemFields: Data?) {
        saved.ownEntry = entry
        saved.ownSystemFields = systemFields
        saved.devices[entry.deviceID] = entry
        noteFormat(entry.writes)
        dirty = true
    }

    /// The save met another copy of this device's entry (a stale change
    /// tag): keep the server's bookkeeping, so the next save replaces it.
    public func registrationConflicted(serverSystemFields: Data?) {
        saved.ownEntry = nil
        saved.ownSystemFields = serverSystemFields
        dirty = true
    }

    /// The zone no longer has this device's entry (it was deleted): the
    /// next save makes it afresh.
    public func registrationIsGone() {
        saved.ownEntry = nil
        saved.ownSystemFields = nil
        saved.devices[deviceID] = nil
        dirty = true
    }

    // MARK: Files

    /// Writes what changed since the last flush. Call it with the zone's
    /// other sync state, before the engine state that acknowledges a fetch.
    public func flush() throws {
        guard dirty else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder.encode(saved).write(to: file, options: .atomic)
        dirty = false
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.dataEncodingStrategy = .base64
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        decoder.dataDecodingStrategy = .base64
        return decoder
    }()
}
