// high-risk: keeps the words of a time capsule letter that is not sealed yet, on this device only
import Foundation
import SwiftUI

/// A new letter that was closed before it was sealed. It waits as one of this
/// library's local decisions, which never sync, and is there again the next
/// time a letter is started.
struct TimeCapsuleDraft: Codable, Equatable {
    static let key = "moments.capsules.draft"
    var title = ""
    var text = ""
    /// The chapter it is about; kept only together with words.
    var tripID: String?

    private var isEmpty: Bool {
        (title + text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func load(from store: any DecisionStore) -> TimeCapsuleDraft {
        store.string(forKey: key)
            .flatMap { (raw: String) -> TimeCapsuleDraft? in try? JSONDecoder().decode(TimeCapsuleDraft.self, from: Data(raw.utf8)) }
            ?? TimeCapsuleDraft()
    }

    /// Replaces the letter kept before; an empty one leaves nothing behind.
    func keep(in store: any DecisionStore) {
        guard self != Self.load(from: store) else { return }
        if isEmpty {
            store.removeObject(forKey: Self.key)
        } else if let data = try? JSONEncoder().encode(self) {
            store.set(String(decoding: data, as: UTF8.self), forKey: Self.key)
        }
    }
}

/// Keeps a letter while it is written and when its sheet closes, however it
/// closes. Once it is sealed, `finish` clears it and nothing is kept again.
@MainActor
final class TimeCapsuleDraftKeeper {
    private let store: any DecisionStore
    /// What this sheet found or kept last: with two windows open, one that
    /// changed nothing neither clears nor brings back the other's letter.
    private var last: TimeCapsuleDraft
    private var isFinished = false

    /// `isNew` false: a sealed letter being changed keeps no draft.
    init(store: any DecisionStore, isNew: Bool) {
        self.store = store
        last = isNew ? .load(from: store) : TimeCapsuleDraft()
        isFinished = !isNew
    }

    func keep(_ draft: TimeCapsuleDraft) {
        guard !isFinished, draft != last else { return }
        draft.keep(in: store)
        last = draft
    }

    /// The sheet closes with these words. What its fields still report while
    /// they go may be shorter, so nothing is kept after them.
    func close(with draft: TimeCapsuleDraft) {
        keep(draft)
        isFinished = true
    }

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        guard TimeCapsuleDraft.load(from: store) == last else { return }
        TimeCapsuleDraft().keep(in: store)
    }
}

extension View {
    /// `shown`: the letter with what an input method is still composing.
    func keepingTimeCapsuleDraft(
        _ draft: TimeCapsuleDraft, with keeper: TimeCapsuleDraftKeeper, shown: (@MainActor () -> TimeCapsuleDraft)? = nil
    ) -> some View {
        task(id: draft) {
            // A pause in typing, so the app ending costs a second of it.
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            keeper.keep(shown?() ?? draft)
        }
        .onDisappear { keeper.keep(shown?() ?? draft) }
    }
}
