// high-risk: keeps the words of a reply in Daily that is not sent yet, on this device only
import Foundation
import SwiftUI

/// Keeps a reply in Daily while it is written and when its field goes away
/// (another page, another filter, scrolled off). It waits as one of this
/// library's local decisions, which never sync, one for each moment, and is
/// back in the field the next time.
@MainActor
final class DailyReplyDraftKeeper {
    static func key(momentID: String) -> String { "moments.daily.replyDraft.\(momentID)" }

    private let store: any DecisionStore
    private let key: String
    /// What this field found or kept last: with two windows open, one that
    /// changed nothing neither clears nor brings back the other's words.
    private var last: String
    /// Just sent: the field still reports these words while it closes.
    private var sent: String?

    init(store: any DecisionStore, momentID: String) {
        self.store = store
        key = Self.key(momentID: momentID)
        last = store.string(forKey: key) ?? ""
    }

    static func words(for momentID: String, in store: any DecisionStore) -> String {
        store.string(forKey: key(momentID: momentID)) ?? ""
    }

    /// Any change after sending starts a new reply, even with the same words.
    func changed(to words: String) {
        if words != sent { sent = nil }
    }

    func keep(_ words: String) {
        guard words != sent else { return }
        sent = nil
        guard words != last else { return }
        write(words)
    }

    func finish(sent words: String) {
        sent = words
        // Another window may have kept words of its own for this moment.
        if (store.string(forKey: key) ?? "") == last { write("") }
        last = ""
    }

    /// An empty reply leaves nothing behind.
    private func write(_ words: String) {
        last = words
        if words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            store.removeObject(forKey: key)
        } else {
            store.set(words, forKey: key)
        }
    }
}

extension View {
    /// `shown`: the words with what an input method is still composing.
    func keepingDailyReply(
        _ words: String, with keeper: DailyReplyDraftKeeper, shown: (@MainActor () -> String)? = nil
    ) -> some View {
        task(id: words) {
            // A pause in typing, so the app ending costs a second of it.
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            keeper.keep(shown?() ?? words)
        }
        .onChange(of: words) { _, words in keeper.changed(to: words) }
        .onDisappear { keeper.keep(shown?() ?? words) }
    }
}
