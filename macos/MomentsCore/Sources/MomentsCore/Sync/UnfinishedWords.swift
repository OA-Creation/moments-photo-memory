// high-risk: sharing: keeps words that are still being written on this device
import Foundation

/// The words being written right now. Autosave puts every pause into the
/// library, so nothing typed is lost; this list keeps those saves from
/// leaving the device until the person is done, so nobody reads half a
/// sentence. Also not in the own zone: the person's Mac passes on to the
/// partner whatever reaches it from there.
///
/// To sync, words on the list are like words written offline: they stay in the
/// queue (``SyncPendingQueue``, on disk) and go out later. The list itself is
/// never stored. When the app ends in any way, nothing is being written any
/// more, and the next launch sends what the queue and the library hold.
///
/// A `box` is one open writing field; two windows may write in the same
/// memory. The editors name a memory here before they save it. Any thread may
/// ask.
public final class UnfinishedWords: @unchecked Sendable {
    /// A box nobody types in counts as finished after this long, so a field
    /// left open on a Mac cannot keep words back for days. The next keystroke
    /// holds them again.
    public static let idleLimit: TimeInterval = 10 * 60

    private struct Box {
        var saved = Set<SyncRecordKey>()
        var removed = Set<SyncRecordKey>()
        var isEmpty = false
        var lastTyped: Date

        /// An emptied box waits until it is left: clearing the text and
        /// walking away must not delete what the partner has.
        func isOpen(at now: Date) -> Bool { isEmpty || now < lastTyped.addingTimeInterval(UnfinishedWords.idleLimit) }
    }

    private let lock = NSLock()
    private var boxes: [String: Box] = [:]

    public init() {}

    /// The person typed in `box`, which is now empty or not.
    public func typed(in box: String, isEmpty: Bool, now: Date = Date()) {
        lock.withLock {
            boxes[box, default: Box(lastTyped: now)].lastTyped = now
            boxes[box]?.isEmpty = isEmpty
        }
    }

    /// An autosave of `box` is about to write or remove these records.
    public func willSave(_ saved: Set<SyncRecordKey>, removing removed: Set<SyncRecordKey> = [], in box: String, now: Date = Date()) {
        lock.withLock {
            boxes[box, default: Box(lastTyped: now)].saved.formUnion(saved)
            boxes[box]?.removed.formUnion(removed)
        }
    }

    /// The person left `box`. Returns whether something waited for that, so a
    /// sync is due.
    @discardableResult
    public func left(_ box: String) -> Bool {
        lock.withLock {
            guard let gone = boxes.removeValue(forKey: box) else { return false }
            return !gone.saved.isEmpty || !gone.removed.isEmpty
        }
    }

    /// Whether this change waits for its box. Taking a photo or a chapter out
    /// of the share also deletes its words from the zone; that never waits,
    /// only a deletion made by the box itself does.
    public func holds(_ key: SyncRecordKey, deleting: Bool, now: Date = Date()) -> Bool {
        lock.withLock {
            guard !boxes.isEmpty else { return false }
            return boxes.values.contains { box in
                guard box.isOpen(at: now) else { return false }
                let named = deleting ? box.removed : box.saved
                return named.contains(key) || named.contains { Self.isVersion(key, of: $0) }
            }
        }
    }

    /// When the next box counts as finished without being left; nil when none
    /// will. A sync is due then.
    public func nextIdleRelease(after now: Date = Date()) -> Date? {
        lock.withLock {
            boxes.values.filter { !$0.isEmpty && $0.isOpen(at: now) && !($0.saved.isEmpty && $0.removed.isEmpty) }
                .map { $0.lastTyped.addingTimeInterval(Self.idleLimit) }.min()
        }
    }

    /// The versions a merge keeps (``SyncMerger``) are named after their
    /// record, and may hold the words as they were in the middle of writing.
    private static func isVersion(_ key: SyncRecordKey, of words: SyncRecordKey) -> Bool {
        key.type == .memoryRevision && words.type != .memoryRevision && key.id.hasPrefix(words.id + ":")
    }
}
