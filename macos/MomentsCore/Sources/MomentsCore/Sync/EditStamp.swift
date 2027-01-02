// high-risk: sync: the change time that says which version of a record is later
import Foundation

/// Every write of a synced record's change time (`updatedAt`, `changedAt`)
/// goes through one of these; `tests/test_edit_stamps.py` finds the others.
extension Date {
    /// When a person changed a record last changed at `previous`: now, but
    /// always later than that version, which may come from a device whose
    /// clock is ahead of this one. Sync keeps the later version. Changed
    /// twice in one edit, with the same `now`, it keeps that time.
    public static func edited(after previous: Date?, now: Date = Date()) -> Date {
        guard let previous, previous != now else { return now }
        // To the millisecond, as sync compares times.
        let last = SyncRecord.normalizedDate(previous)
        return last < SyncRecord.normalizedDate(now) ? now : SyncRecord.normalizedDate(last.addingTimeInterval(0.001))
    }

    /// When the app changed a record by itself: now, but when this clock is
    /// behind, the same millisecond as the version it changed. So it never
    /// takes the later place of a person's edit. The few microseconds tell
    /// the pages here that the record changed; sync does not see them.
    public static func touched(after previous: Date?, now: Date = Date()) -> Date {
        guard let previous, now < previous else { return now }
        return previous.addingTimeInterval(0.00001)
    }
}
