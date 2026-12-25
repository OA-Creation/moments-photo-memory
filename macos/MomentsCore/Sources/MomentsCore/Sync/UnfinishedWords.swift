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

    private struct Box {
        var words = Set<SyncRecordKey>()
        var lastTyped: Date
        var idleAt: Date { lastTyped.addingTimeInterval(UnfinishedWords.idleLimit) }
    }

    private let lock = NSLock()
    private var boxes: [String: Box] = [:]

    public init() {}

    /// The person typed in `box`.
    public func typed(in box: String, now: Date = Date()) {
        lock.withLock { boxes[box, default: Box(lastTyped: now)].lastTyped = now }
    }

    /// An autosave of `box` is about to write these records.
    public func willSave(_ words: Set<SyncRecordKey>, in box: String, now: Date = Date()) {
        lock.withLock { boxes[box, default: Box(lastTyped: now)].words.formUnion(words) }
    }

    /// The person left `box`. Returns whether something waited for that, so a
    /// sync is due.
    @discardableResult
    public func left(_ box: String) -> Bool {
        lock.withLock { boxes.removeValue(forKey: box)?.words.isEmpty == false }
    }

    /// Whether a save of this record waits for its box.
    public func holds(_ key: SyncRecordKey, now: Date = Date()) -> Bool {
        lock.withLock {
            guard !boxes.isEmpty else { return false }
            return boxes.values.contains { box in
                now < box.idleAt && (box.words.contains(key) || box.words.contains { Self.isVersion(key, of: $0) })
            }
        }
    }

    /// When the next box counts as finished without being left; nil when none
    /// will. A sync is due then.
    public func nextIdleRelease(after now: Date = Date()) -> Date? {
        lock.withLock { boxes.values.filter { !$0.words.isEmpty && now < $0.idleAt }.map(\.idleAt).min() }
    }

    /// The versions a merge keeps (``SyncMerger``) are named after their
    /// record, and may hold the words as they were in the middle of writing.
    private static func isVersion(_ key: SyncRecordKey, of words: SyncRecordKey) -> Bool {
        key.type == .memoryRevision && words.type != .memoryRevision && key.id.hasPrefix(words.id + ":")
    }
}
