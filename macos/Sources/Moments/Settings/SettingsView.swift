import SwiftUI

/// Settings is one page: sharing with your partner, your places, AI
/// organizing, chapter films, backups, and which version this is. What the two of you are
/// called comes from your names in the photos (the people marked "Me" and
/// "Sweetheart"), so it is not set here. Everything else the app decides on
/// its own (the language follows the Mac, photos are organized after every
/// import), so there is nothing else to set.
struct SettingsView: View {
    /// Without a store there is nothing to share yet; a backup can still be
    /// restored, which is how a library that can't be opened comes back.
    var hasStore = true
    /// Times the page was closed, so a section can tell Settings opening
    /// again from its rows scrolling back into sight (a grouped Form drops
    /// the rows it doesn't show).
    @State private var closings = 0

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                SharingSettingsSections(hasStore: hasStore)
                if hasStore { KnownPlacesSettingsSection() }
                AISettingsSections(opening: closings)
                if hasStore { FilmSettingsSection() }
                if hasStore { ChapterJudgeSettingsSection() }
                BackupSettingsSection(hasStore: hasStore)
                AboutSettingsSection(hasStore: hasStore)
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(Paper.canvas)
            .tint(Paper.accent)
            .frame(width: SettingsLayout.width, height: SettingsLayout.height)
            .accessibilityIdentifier("settings.page")
            // A section asked for elsewhere ("Go to Settings" under a
            // memory), when Settings opens or while it is open.
            .onAppear { jump(proxy) }
            .onDisappear { closings += 1 }
            .onReceive(NotificationCenter.default.publisher(for: SettingsJump.notification)) { _ in jump(proxy) }
        }
    }

    private func jump(_ proxy: ScrollViewProxy) {
        guard let section = SettingsJump.take() else { return }
        Task { @MainActor in
            // Once the page has laid out its rows, and twice more: a window
            // still opening on a slow Mac drops a scroll asked for too soon.
            for wait in [150, 350, 1_000] {
                try? await Task.sleep(for: .milliseconds(wait))
                proxy.scrollTo(section, anchor: .top)
            }
        }
    }
}

/// Settings is its own window, as on every Mac, at one fixed size.
enum SettingsLayout {
    static let width: CGFloat = 600
    /// Tall enough for the whole page with sharing unavailable and AI on
    /// with a custom model's fields and a one-line status. A longer page
    /// (a failure's two-line status, its Details opened) scrolls.
    static let height: CGFloat = 750
}
