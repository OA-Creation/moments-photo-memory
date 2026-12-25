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
/// memory. An editor names a memory here before it saves it. Any thread may
/// ask.
///
/// Deletions never wait here, as taking a photo or a chapter out of the share
/// is one too. So a box emptied for a moment must not delete a memory that
/// was there before: the editor puts the earlier words back into the library
/// until the box is left.
public final class UnfinishedWords: @unchecked Sendable {
    /// A box nobody types in counts as finished after this long, so a field
    /// left open on a Mac cannot keep words back for days. The next keystroke
    /// holds them again.
    public static let idleLimit: TimeInterval = 10 * 60
    /// The app's one list: every editor names its words here, and every zone asks.
    public static let shared = UnfinishedWords()
    /// Posted when a box that kept words back was left: a sync is due.
    public static let released = Notification.Name("moments.unfinishedWordsReleased")

    private struct Box {
        var words = Set<SyncRecordKey>()
        var lastTyped: Date
        var isPinned = false
        var idleAt: Date { isPinned ? .distantFuture : lastTyped.addingTimeInterval(UnfinishedWords.idleLimit) }
    }

    private let lock = NSLock()
    private var boxes: [String: Box] = [:]

    public init() {}

    /// The person typed in `box`. True when that starts a sitting, or starts it
    /// again after its words counted as finished: whatever the library holds
    /// of them now may be with other devices already.
    @discardableResult
    public func typed(in box: String, now: Date = Date()) -> Bool {
        lock.withLock {
            let starts = boxes[box].map { !(now < $0.idleAt) } ?? true
            boxes[box, default: Box(lastTyped: now)].lastTyped = now
            return starts
        }
    }

    /// An autosave of `box` is about to write these records.
    public func willSave(_ words: Set<SyncRecordKey>, in box: String, now: Date = Date()) {
        lock.withLock { boxes[box, default: Box(lastTyped: now)].words.formUnion(words) }
    }

    /// A save is about to keep these words as an earlier version of a memory.
    /// Another box may still be writing them, so it keeps the version too.
    public func willKeep(_ version: SyncRecordKey, of words: SyncRecordKey) {
        lock.withLock {
            for (id, box) in boxes where box.words.contains(words) { boxes[id]?.words.insert(version) }
        }
    }

    /// The person left `box`. Returns whether something waited for that, and
    /// says so with ``released``.
    @discardableResult
    public func left(_ box: String) -> Bool {
        let waited = lock.withLock { boxes.removeValue(forKey: box)?.words.isEmpty == false }
        if waited { NotificationCenter.default.post(name: Self.released, object: self) }
        return waited
    }

    /// The words of `box` must not go at all, but the library could not take
    /// them out yet: only ``left(_:)`` ends that, no idle limit or ``leaveAll()``.
    public func pin(_ box: String) {
        lock.withLock { boxes[box]?.isPinned = true }
    }

    /// Everything counts as finished: the person asked to send all there is.
    public func leaveAll() {
        lock.withLock { boxes = boxes.filter { $0.value.isPinned } }
    }

    /// The same for the boxes that keep one of these records back: the person
    /// asked to send what one zone still waits for.
    public func leave(holding keys: Set<SyncRecordKey>) {
        lock.withLock {
            boxes = boxes.filter { (_, box: Box) -> Bool in box.isPinned || !keys.contains { Self.holds($0, in: box) } }
        }
    }

    /// Whether a save of this record waits for its box.
    public func holds(_ key: SyncRecordKey, now: Date = Date()) -> Bool {
        lock.withLock {
            guard !boxes.isEmpty else { return false }
            return boxes.values.contains { box in now < box.idleAt && Self.holds(key, in: box) }
        }
    }

    private static func holds(_ key: SyncRecordKey, in box: Box) -> Bool {
        box.words.contains(key) || box.words.contains { isVersion(key, of: $0) }
    }

    /// When the next box counts as finished without being left; nil when none
    /// will. A sync is due then.
    public func nextIdleRelease(after now: Date = Date()) -> Date? {
        lock.withLock { boxes.values.filter { !$0.isPinned && !$0.words.isEmpty && now < $0.idleAt }.map(\.idleAt).min() }
    }

    var isEmpty: Bool { lock.withLock { boxes.isEmpty } }

    /// The versions a merge keeps (``SyncMerger``) are named after their
    /// record, and may hold the words as they were in the middle of writing.
    private static func isVersion(_ key: SyncRecordKey, of words: SyncRecordKey) -> Bool {
        key.type == .memoryRevision && words.type != .memoryRevision && key.id.hasPrefix(words.id + ":")
    }
}

extension SyncCoordinator {
    /// Queued saves that wait for their box: not stuck, and not counted as
    /// waiting to be sent.
    public func savesBeingWritten(now: Date = Date()) -> Set<SyncRecordKey> {
        guard let unfinishedWords, !unfinishedWords.isEmpty else { return [] }
        return Set(pending.keys(for: .save).filter { unfinishedWords.holds($0, now: now) })
    }

    /// Whether the queue holds anything besides words still being written.
    public func hasChangesToSend(now: Date = Date()) -> Bool {
        pending.count > savesBeingWritten(now: now).count
    }
}
