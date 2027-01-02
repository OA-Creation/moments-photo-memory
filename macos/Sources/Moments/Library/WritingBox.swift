// high-risk: sharing: tells sync which words are still being written, and keeps the earlier ones while a box is empty
import Foundation
import MomentsCore

/// One open writing field of a photo's memory, on the Mac and the iPhone: it
/// names what it saves while typing in ``UnfinishedWords``, so the words leave
/// this device only once the person is done. When the field goes away in any
/// other way, so does its entry.
@MainActor
final class WritingBox {
    private let list: UnfinishedWords
    private let id: String = UUID().uuidString
    /// The words other devices may have: what the library held before the
    /// first key of this sitting. Nil when there was no memory.
    private var wordsBefore: String?
    /// Words from elsewhere that this box saved over while its draft hid them.
    /// The person never saw them, so emptying the box puts them back.
    private(set) var unseenWords: String?

    init(list: UnfinishedWords = .shared) {
        self.list = list
    }

    deinit { list.left(id) }

    /// A key was pressed; `stored` is what the library holds now. True when
    /// other devices may have those words, as nothing was being written.
    @discardableResult
    func typed(stored: @autoclosure () -> String?) -> Bool {
        guard list.typed(in: id) else { return false }
        wordsBefore = stored()
        return true
    }

    /// The box is about to replace words that came from elsewhere meanwhile:
    /// those are what other devices have. Nil when the memory was deleted
    /// there. `isShown` when the field shows them, so the person knows them.
    func found(_ text: String?, isShown: Bool = false) {
        wordsBefore = text
        unseenWords = isShown ? nil : text
    }

    /// Called before the library saves these records of a pause in typing.
    func willSave(_ words: Set<SyncRecordKey>) {
        list.willSave(words, in: id)
    }

    /// A save is about to keep the memory's words as an earlier version.
    func willKeep(_ version: SyncRecordKey, of words: SyncRecordKey) {
        list.willKeep(version, of: words)
    }

    /// The person is done here. Called after the last save.
    func left() {
        unseenWords = nil
        list.left(id)
    }

    /// The library could not take these words out again: they stay here, also
    /// when all others may go, until this box is dropped.
    func holdUntilDropped() {
        list.pin(id)
    }

    /// Whether an emptied box may delete this memory: it still says what the
    /// field last showed (each editor's baseline). Newer words from elsewhere
    /// stay, the person never saw them.
    static func isUnchanged(_ memory: Memory, since baseline: LibraryMemorySnapshot?) -> Bool {
        memory.id == baseline?.id && memory.text == baseline?.text
    }

    enum EmptyPause: Equatable {
        /// The library stays as it is.
        case keep
        /// The memory has its earlier words again: save it.
        case putBack
        /// The memory began in this sitting and nobody has it: delete it.
        case remove
    }

    /// Typing paused with nothing in the box. Deleting a memory cannot wait
    /// in sync, so one that was there before gets its earlier words back
    /// until the box is left. One that changed from elsewhere is not touched.
    func pausedEmpty(_ memory: Memory?, baseline: LibraryMemorySnapshot?) -> EmptyPause {
        guard let memory, Self.isUnchanged(memory, since: baseline) else { return .keep }
        guard let earlier = unseenWords ?? wordsBefore else { return .remove }
        guard memory.text != earlier else { return .keep }
        willSave([SyncRecordKey(.memory, memory.id)])
        memory.text = earlier
        memory.updatedAt = .edited(after: memory.updatedAt)
        memory.updatedBy = MomentsAccount.localID
        memory.revision += 1
        return .putBack
    }
}
