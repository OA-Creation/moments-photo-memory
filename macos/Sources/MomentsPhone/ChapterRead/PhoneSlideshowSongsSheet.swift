import MomentsCore
import SwiftUI

/// The person's own slideshow songs on the iPhone: rename, remove, import.
struct PhoneSlideshowSongsSheet: View {
    @Bindable var music: SlideshowOwnMusic

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(alignment: .leading, spacing: 12) {
                    if !music.songs.isEmpty {
                        SlideshowSongRows(music: music, verticalPadding: 2) { song, rename in
                            Menu {
                                Button(action: rename) { Label("Rename", systemImage: "pencil") }
                                    .accessibilityIdentifier("slideshow.songs.rename")
                                Button(role: .destructive) { music.removing = song } label: { Label("Remove", systemImage: "trash") }
                                    .accessibilityIdentifier("slideshow.songs.remove")
                            } label: {
                                Image(systemName: "ellipsis").foregroundStyle(Paper.ink)
                                    .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control).contentShape(Rectangle())
                            }
                            .accessibilityLabel(String(localized: "More")).accessibilityIdentifier("slideshow.songs.menu")
                        }
                        .phoneGroup()
                    }
                    Text("Kept on this iPhone. Never shared with your partner.", tableName: "Review")
                        .font(.footnote).foregroundStyle(Paper.muted).padding(.horizontal, 4)
                }
            }
            .navigationTitle(Text("My Music", tableName: "Review"))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { music.startImport() } label: {
                        if music.isImporting { SlideshowImportSpinner() } else { Image(systemName: "plus") }
                    }
                    .disabled(music.isImporting)
                    .accessibilityLabel(String(localized: "Import Music…", table: "Review")).accessibilityIdentifier("slideshow.songs.import")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .confirm) { music.isManaging = false }.accessibilityIdentifier("slideshow.songs.done")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .slideshowMusicImport(music, inList: true)
        .accessibilityElement(children: .contain).accessibilityIdentifier("slideshow.songs")
    }
}
