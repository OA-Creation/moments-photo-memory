import MomentsCore
import SwiftUI

/// The person's own slideshow songs on the Mac: rename, remove, import.
struct MacSlideshowSongsSheet: View {
    @Bindable var music: SlideshowOwnMusic

    var body: some View {
        PaperSheet(String(localized: "My Music", table: "Review")) {
            VStack(alignment: .leading, spacing: 10) {
                if !music.songs.isEmpty {
                    ScrollView {
                        SlideshowSongRows(music: music, verticalPadding: 8) { song, rename in
                            TrailingMenuButton(identifier: "slideshow.songs.menu", accessibilityLabel: String(localized: "More"), style: .borderless) {
                                TrailingMenuItem.action(title: String(localized: "Rename"), identifier: "slideshow.songs.rename", action: rename)
                                TrailingMenuItem.action(title: String(localized: "Remove"), isDestructive: true, identifier: "slideshow.songs.remove") { music.removing = song }
                            } label: {
                                Image(systemName: "ellipsis").frame(width: 22, height: 22).contentShape(Rectangle())
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: 260)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
                }
                Text("Kept on this Mac. Never shared with your partner.", tableName: "Review")
                    .font(.caption).foregroundStyle(Paper.muted)
            }
        } footer: {
            HStack(spacing: 10) {
                Button { music.startImport() } label: { Label(String(localized: "Import Music…", table: "Review"), systemImage: "plus") }
                    .disabled(music.isImporting).accessibilityIdentifier("slideshow.songs.import")
                if music.isImporting { SlideshowImportSpinner() }
                Spacer(minLength: 10)
                // Esc, not Return: Return ends a rename, and Esc first drops one.
                Button("Done") { music.isManaging = false }
                    .buttonStyle(.borderedProminent).keyboardShortcut(music.renamingID == nil ? .cancelAction : nil).accessibilityIdentifier("slideshow.songs.done")
            }
            .layoutPriority(1)
        }
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .slideshowMusicImport(music, inList: true)
        .accessibilityElement(children: .contain).accessibilityIdentifier("slideshow.songs")
    }
}
