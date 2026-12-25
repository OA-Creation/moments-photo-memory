import MomentsCore
import SwiftUI
import UniformTypeIdentifiers

extension SlideshowOwnMusic {
    static func message(for failure: Failure) -> String {
        let name = failure.songName
        switch failure.error {
        case .notPlayable:
            return String(localized: "“\(name)” may be copy-protected or damaged. Songs from an Apple Music subscription can’t be imported; your own music files, such as MP3 or M4A, can.", table: "Review")
        case .notDownloaded:
            return String(localized: "“\(name)” hasn’t been downloaded from iCloud yet. Connect to the internet and try again.", table: "Review")
        case .notCopied:
            return String(localized: "“\(name)” couldn’t be copied. Check that there is enough free space and try again.", table: "Review")
        }
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds.rounded()).formatted(.time(pattern: seconds < 3600 ? .minuteSecond : .hourMinuteSecond))
    }
}

extension View {
    /// The file window and the "couldn't be imported" alert. They must sit on
    /// what is in front: the slideshow, or the list of songs over it.
    func slideshowMusicImport(_ music: SlideshowOwnMusic, inList: Bool) -> some View {
        modifier(SlideshowMusicImport(music: music, inList: inList))
    }
}

private struct SlideshowMusicImport: ViewModifier {
    @Bindable var music: SlideshowOwnMusic
    let inList: Bool

    func body(content: Content) -> some View {
        let isInFront = music.isManaging == inList
        content
            .fileImporter(
                isPresented: Binding(get: { music.isPickingFile && isInFront }, set: { if !$0 { music.isPickingFile = false } }),
                allowedContentTypes: [.audio]
            ) { music.picked($0) }
            .alert(
                Text("This song couldn’t be imported", tableName: "Review"),
                isPresented: Binding(get: { music.failure != nil && isInFront }, set: { if !$0 { music.failure = nil } }),
                presenting: music.failure
            ) { _ in
                Button("OK") { music.failure = nil }
            } message: { failure in
                Text(verbatim: SlideshowOwnMusic.message(for: failure))
            }
    }
}

/// The small spinner beside "Importing…" (approved mock-up of 2026-12-25).
struct SlideshowImportSpinner: View {
    var body: some View {
        // design-allow: raw-spinner 定稿样稿里和「正在导入…」并排的小转圈，不是等待浮层
        ProgressView().controlSize(.mini)
    }
}

/// Cuts a long song name at `limit`; a short one takes only the room it needs,
/// which `frame(maxWidth:)` would not do.
struct SlideshowSongTitleWidth: Layout {
    let limit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: min(proposal.width ?? limit, limit), height: proposal.height)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// The list of the person's songs, inside each app's own sheet: a tap on a
/// name renames it, the "···" menu renames or removes.
struct SlideshowSongRows<RowMenu: View>: View {
    @Bindable var music: SlideshowOwnMusic
    let verticalPadding: CGFloat
    @ViewBuilder let menu: (_ song: SlideshowSong, _ rename: @escaping () -> Void) -> RowMenu

    var body: some View {
        VStack(spacing: 0) {
            ForEach(music.songs) { song in
                row(song)
                if song.id != music.songs.last?.id { Rectangle().fill(Paper.line).frame(height: 0.5) }
            }
        }
        // Not a confirmation dialog: the iPhone would leave out its Cancel button.
        .alert(
            music.removing.map { String(localized: "Remove “\($0.title)”?") } ?? "",
            isPresented: Binding(get: { music.removing != nil }, set: { if !$0 { music.removing = nil } }),
            presenting: music.removing
        ) { song in
            Button("Remove", role: .destructive) { music.remove(song) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Only the copy in Moments is removed. Your own file stays.", tableName: "Review")
        }
    }

    private func row(_ song: SlideshowSong) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "music.note").foregroundStyle(Paper.muted).accessibilityHidden(true)
            if music.renamingID == song.id {
                SlideshowSongNameField(music: music, song: song)
            } else {
                Button { music.renamingID = song.id } label: {
                    Text(verbatim: song.title).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityHint(Text("Rename")).accessibilityIdentifier("slideshow.songs.title")
            }
            Text(verbatim: SlideshowOwnMusic.durationText(song.duration)).font(.callout.monospacedDigit()).foregroundStyle(Paper.muted)
            menu(song) { music.renamingID = song.id }
        }
        .foregroundStyle(Paper.ink)
        .padding(.horizontal, 12).padding(.vertical, verticalPadding)
    }
}

/// The field a song is renamed in. Each row has its own text, so a name being
/// typed never lands in the next row, and choosing Rename again changes nothing.
private struct SlideshowSongNameField: View {
    let music: SlideshowOwnMusic
    let song: SlideshowSong
    @State private var draft: String
    @State private var isDropped = false
    @FocusState private var isFocused: Bool

    init(music: SlideshowOwnMusic, song: SlideshowSong) {
        self.music = music
        self.song = song
        _draft = State(initialValue: song.title)
    }

    var body: some View {
        TextField(String(localized: "Song name", table: "Review"), text: $draft)
            .textFieldStyle(.plain).focused($isFocused).onSubmit { end() }
            #if os(macOS)
            .onExitCommand { isDropped = true; music.renamingID = nil }
            .savesBeforeQuit(when: true) { save() }
            #endif
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Paper.well, in: .rect(cornerRadius: PaperRadius.photo))
            .overlay { RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous).stroke(Paper.accent, lineWidth: 1.5) }
            .accessibilityIdentifier("slideshow.songs.field")
            // The field can take the focus only from the next pass on.
            .onAppear { Task { isFocused = true } }
            .onChange(of: isFocused) { _, focused in if !focused { end() } }
            .onDisappear { end() }
    }

    /// Saves, and closes this field unless a rename has begun on another row.
    private func end() {
        save()
        if music.renamingID == song.id { music.renamingID = nil }
    }

    private func save() {
        if !isDropped, draft != song.title { music.rename(song, to: draft) }
    }
}
