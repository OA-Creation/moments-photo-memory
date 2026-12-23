import AppKit
import SwiftUI

/// Words still in a field when Moments quits. Quitting removes no view, so
/// neither the pause that saves a memory nor leaving the field comes any
/// more: every field with unsaved words says here how to save them.
@MainActor
final class QuitSaves {
    static let shared = QuitSaves()

    @MainActor
    final class Entry {
        /// Kept up to date by the field, so it never works on photos or
        /// memories that were on screen earlier.
        var save: () -> Void = {}
    }

    private var entries: [Entry] = []
    /// While `saveBeforeQuitting` runs.
    private(set) var isQuitting = false

    func add(_ entry: Entry) {
        if !entries.contains(where: { $0 === entry }) { entries.append(entry) }
    }

    func remove(_ entry: Entry) {
        entries.removeAll { $0 === entry }
    }

    /// Saves every field's words. The fields stay registered, because the
    /// person may still choose not to quit; saving twice changes nothing.
    func saveAll() {
        for entry in entries { entry.save() }
    }

    /// Before quitting: ends typing, which takes in words an input method has
    /// not confirmed and a name typed in the title bar, then saves the fields
    /// and the decisions still waiting for their turn on the main thread.
    func saveBeforeQuitting() {
        isQuitting = true
        defer { isQuitting = false }
        for window in NSApp.windows { window.makeFirstResponder(nil) }
        saveAll()
        LibraryDecisions.shared.writeNow()
    }
}

private struct SavesBeforeQuit: ViewModifier {
    let hasWords: Bool
    let save: () -> Void
    @State private var entry = QuitSaves.Entry()

    func body(content: Content) -> some View {
        entry.save = save
        return content
            .onChange(of: hasWords, initial: true) { _, hasWords in
                if hasWords {
                    QuitSaves.shared.add(entry)
                } else {
                    QuitSaves.shared.remove(entry)
                }
            }
            .onDisappear { QuitSaves.shared.remove(entry) }
    }
}

extension View {
    /// Runs `save` when Moments quits while `hasWords`. Say true from the
    /// moment the field has the focus: words an input method has not confirmed
    /// reach the field only while quitting. `save` must do nothing
    /// when there is nothing new, as it can run after the field saved itself.
    func savesBeforeQuit(when hasWords: Bool, _ save: @escaping () -> Void) -> some View {
        modifier(SavesBeforeQuit(hasWords: hasWords, save: save))
    }
}
