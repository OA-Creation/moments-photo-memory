import SwiftUI

/// Settings is one page: sharing with your partner, your places, AI
/// organizing, chapter films, backups, and which version this is. What the two of you are
/// called comes from your names in the photos (the people marked "Me" and
/// "Sweetheart"), so it is not set here. Everything else the app decides on
/// its own (the language follows the Mac, photos are organized after every
/// import), so there is nothing else to set.
struct SettingsView: View {
    /// Without a store there is nothing to share or back up yet.
    var hasStore = true

    var body: some View {
        Form {
            SharingSettingsSections(hasStore: hasStore)
            if hasStore { KnownPlacesSettingsSection() }
            AISettingsSections()
            if hasStore { FilmSettingsSection() }
            if hasStore { ChapterJudgeSettingsSection() }
            if hasStore { BackupSettingsSection() }
            AboutSettingsSection(hasStore: hasStore)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Paper.canvas)
        .tint(Paper.accent)
        .frame(width: SettingsLayout.width, height: SettingsLayout.height)
        .accessibilityIdentifier("settings.page")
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
