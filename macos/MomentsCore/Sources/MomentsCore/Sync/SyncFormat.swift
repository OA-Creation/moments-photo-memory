// high-risk: the sync format: what each format version means, and when a device writes a newer one or stops syncing (old and new app versions share one zone)
import Foundation

// Old and new app versions side by side in one zone.
//
// Two people with a Mac and an iPhone each never update in the same minute,
// so for days a zone is synced by builds of different ages. A new field or a
// new record type needs nothing special: an older build skips what it does
// not know, and CloudKit keeps the fields a save leaves out (to be confirmed
// on the real service by the sharing lab; until then, assume an older build
// may drop a field it does not know when it saves the record). What does need
// care is a change in what records *mean* (a field now read differently,
// someone else now allowed to write it): an older build would misread the
// newer records, or overwrite them with its own reading.
//
// Such a change raises the sync format (``SyncFormat/current``). Every
// device lists itself in each zone it syncs (``SyncDeviceRegistration``):
// the newest format it reads, the one it writes, when it last synced. A
// device writes a newer format only once every device that synced in the
// last 30 days reads it, so nobody has to remember to ship "reads it"
// before "writes it" (``SyncFormatGate``). Every record carries the format
// it was written in (``SyncSchema/formatField``). Should a device still
// meet a format it cannot read (it was away for over 30 days, say), it
// stops syncing and asks to be updated; the person can still look and
// write, and what they write waits on the device (``SyncDeviceRegistry``).
//
// Builds from before device lists (app 0.10 and earlier) never list
// themselves, so no device can see them, and they rewrite records without
// a format of their own. Before ``SyncFormat/current`` goes above 1, every
// device in use must run a build that lists itself.

/// The sync format of the records in a zone.
public enum SyncFormat {
    /// The newest format this build reads and writes. Raise it only when the
    /// meaning of a field or who may write it changes, never for a new field
    /// or record type. A raise ships with the code that can still write the
    /// format below it while an older device is in use
    /// (``oldestWritable``), and with a fixed sample of the format below
    /// (see the sync format sample tests).
    public static let current = 1

    /// The format of the own zone once it holds something that rests, or may
    /// rest, on a guest. Versions that read only ``current`` know no guests:
    /// they would hand it to today's partner, and delete words about a host's
    /// chapter. Without a guest nothing is ever written in it, and no other
    /// zone has it.
    public static let guests = 2

    /// The newest format this build reads in a zone.
    public static func newest(in space: SyncSpace) -> Int { space == .own ? guests : current }

    /// The oldest format this build can still write. A device in use that
    /// reads only older formats than this is left behind: the zone moves on
    /// and that device asks to be updated.
    public static let oldestWritable = 1

    /// A device that synced within this time counts as in use, and the
    /// others keep writing a format it reads.
    public static let activeWindow: TimeInterval = 30 * 24 * 60 * 60

    /// A device in use lists itself again at least this often, so the
    /// others see it as in use.
    public static let registrationRefresh: TimeInterval = 24 * 60 * 60

    /// The format a record from the server was written in. Records written
    /// before formats existed carry none: they are format 1.
    public static func format(of wireRecord: SyncRecord) -> Int {
        wireRecord.fields[SyncSchema.formatField]?.intValue ?? 1
    }

    /// The record as it leaves, saying which format it is written in.
    public static func stamped(_ wireRecord: SyncRecord, format: Int) -> SyncRecord {
        var copy = wireRecord
        copy.fields[SyncSchema.formatField] = .int(format)
        return copy
    }
}

/// What a device may do in a zone, given what it knows of the zone.
public struct SyncFormatDecision: Equatable, Sendable {
    /// The format to write records in, or nil when this device has met a
    /// format it cannot read and must stop syncing until it is updated.
    public var writeFormat: Int?
    /// The newest format any device has written in the zone, as far as this
    /// device knows. It never goes down: records in it may be anywhere.
    public var zoneFormat: Int
    /// Devices in use that do not read this build's newest format yet and
    /// still read what the zone is written in, so the zone stays below this
    /// build's format for now. Devices that read only older formats than
    /// `writeFormat` are not holding anyone back: they are left behind and
    /// will ask to be updated. For diagnostics.
    public var heldBackBy: [SyncDeviceRegistration]

    public init(writeFormat: Int?, zoneFormat: Int, heldBackBy: [SyncDeviceRegistration] = []) {
        self.writeFormat = writeFormat
        self.zoneFormat = zoneFormat
        self.heldBackBy = heldBackBy
    }

    /// This device must be updated before it syncs again.
    public var needsUpdate: Bool { writeFormat == nil }
}

/// Which format a device writes in a zone. Pure: what the zone holds and
/// what this build can do go in, the decision comes out.
public enum SyncFormatGate {
    /// - Parameters:
    ///   - reads: the newest format this build reads (and writes).
    ///   - wants: the newest format anything here needs, `reads` if nil. A
    ///     zone does not move on for less.
    ///   - oldestWritable: the oldest format this build can still write.
    ///   - ownDeviceID: this device, whose own entry in `devices` is not
    ///     counted as another device.
    ///   - devices: the zone's device list as last fetched (any age).
    ///   - highestFormatSeen: the newest format of any record this device
    ///     has met in the zone, read or refused.
    public static func decide(
        reads: Int = SyncFormat.current,
        wants: Int? = nil,
        oldestWritable: Int = SyncFormat.oldestWritable,
        ownDeviceID: String,
        devices: [SyncDeviceRegistration],
        highestFormatSeen: Int,
        now: Date,
        activeWindow: TimeInterval = SyncFormat.activeWindow
    ) -> SyncFormatDecision {
        // What has been written stays written, whoever wrote it and however
        // long ago: the zone format is the newest of them all.
        let zoneFormat = devices.reduce(max(1, highestFormatSeen)) { max($0, $1.writes) }
        guard zoneFormat <= reads else {
            return SyncFormatDecision(writeFormat: nil, zoneFormat: zoneFormat)
        }
        let others = devices.filter { $0.deviceID != ownDeviceID && $0.isActive(now: now, window: activeWindow) }
        let everyoneReads = others.reduce(min(wants ?? reads, reads)) { min($0, $1.reads) }
        let write = max(zoneFormat, everyoneReads, oldestWritable)
        let heldBackBy = others.filter { $0.reads < min(wants ?? reads, reads) && $0.reads >= write }.sorted { $0.deviceID < $1.deviceID }
        return SyncFormatDecision(writeFormat: write, zoneFormat: zoneFormat, heldBackBy: heldBackBy)
    }
}
