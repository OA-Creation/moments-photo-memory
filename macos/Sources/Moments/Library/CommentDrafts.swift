// high-risk: keeps the words of a comment that is not sent yet, on this device only
import Foundation
import Observation

/// What is being typed in each comment field, so moving to another photo or
/// page, or quitting, never loses it. The words wait among this library's
/// local decisions, which never sync, one for each field, until they are sent
/// or cancelled; nothing here sends them.
@MainActor
@Observable
final class CommentDrafts {
    static let shared = CommentDrafts(store: LibraryDecisions.shared, quitSaves: .shared)

    static func key(memoryID: String, parentID: String?) -> String {
        "moments.comments.draft.\(memoryID)|\(parentID ?? "")"
    }

    /// Fields typed in or emptied since the launch; the store has the others.
    private var texts: [String: String] = [:]
    @ObservationIgnored private var unkept: Set<String> = []
    @ObservationIgnored private var pause: Task<Void, Never>?
    @ObservationIgnored private let store: any DecisionStore
    @ObservationIgnored private let quitSaves: QuitSaves
    @ObservationIgnored private let quitEntry = QuitSaves.Entry()

    init(store: any DecisionStore, quitSaves: QuitSaves) {
        self.store = store
        self.quitSaves = quitSaves
        quitEntry.save = { [weak self] in self?.keep() }
    }

    func text(for key: String) -> String {
        texts[key] ?? store.string(forKey: key) ?? ""
    }

    func setText(_ words: String, for key: String) {
        guard words != text(for: key) else { return }
        texts[key] = words
        unkept.insert(key)
        quitSaves.add(quitEntry)
        pause?.cancel()
        pause = Task { [weak self] in
            // A pause in typing, so the app being killed costs a second of it.
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.keep()
        }
    }

    /// Sent or cancelled: nothing is left behind.
    func clear(_ key: String) {
        texts[key] = ""
        unkept.remove(key)
        store.removeObject(forKey: key)
    }

    private func keep() {
        for key in unkept {
            let words: String = text(for: key)
            if words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                store.removeObject(forKey: key)
            } else {
                store.set(words, forKey: key)
            }
        }
        unkept = []
        quitSaves.remove(quitEntry)
    }
}
