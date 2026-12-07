// high-risk: sharing: holds sending back while iCloud storage is full
import Foundation

/// Holds sending back while iCloud storage is full (CloudKit refused a save
/// with `quotaExceeded`), and says when to try again.
///
/// The shared zone counts against the owner's storage, whoever wrote to it;
/// the two people are expected to share one Family Sharing plan, so the app
/// says only that iCloud is full.
///
/// A change CloudKit refused for lack of space stays in the pending queue:
/// nothing on this device is lost, and it goes out once there is room. Until
/// the next try nothing is sent, so a full account is not asked to take the
/// same records (and their previews) over and over. Tries come further apart
/// each time, up to an hour; the person can try at once (Sync now), and a
/// launch always tries.
public struct SyncStorageHold: Equatable, Sendable {
    /// The waits before the first, second and later tries.
    public static let retryDelays: [TimeInterval] = [10 * 60, 30 * 60, 60 * 60]

    /// Whether iCloud refused saves for lack of space and no save has gone
    /// through since.
    public private(set) var isFull = false
    /// When to send again; nil when nothing is held back.
    public private(set) var retryAt: Date?
    private var refusals = 0

    public init() {}

    /// Whether sending waits for now.
    public func holds(now: Date) -> Bool {
        guard isFull, let retryAt else { return false }
        return now < retryAt
    }

    /// CloudKit refused a save because iCloud storage is full. Every record
    /// of one send fails together; only the first refusal of a try sets the
    /// next wait.
    public mutating func refused(now: Date) {
        isFull = true
        if holds(now: now) { return }
        let delays = Self.retryDelays
        retryAt = now.addingTimeInterval(delays[min(refusals, delays.count - 1)])
        refusals += 1
    }

    /// Send on the next pass, without waiting (the wait is over, the person
    /// asked, or the app started). The message stays until a save goes
    /// through.
    public mutating func tryNow() {
        retryAt = nil
    }

    /// A save went through: there is room again.
    public mutating func saved() {
        self = SyncStorageHold()
    }
}
