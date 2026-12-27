import MomentsCore
import SwiftUI

/// Settings › Sharing: the chapters shared with friends, one row each. Not
/// there while none is.
struct OwnerChaptersSettingsSection: View {
    @Environment(\.chapterFriends) private var friends
    /// The shared chapter whose sheet is open: shared again it has a new ID,
    /// so a sheet never opens by itself.
    @State private var opened: FriendChapter.ID?

    var body: some View {
        if let friends, friends.isEnabled, !friends.ownChapters.isEmpty {
            Section(String(localized: "Shared with friends", table: "ChapterFriends")) {
                ForEach(friends.ownChapters) { (chapter: FriendChapter) in row(chapter) }
            }
        }
    }

    private func row(_ chapter: FriendChapter) -> some View {
        let first: FriendChapter.Photo? = chapter.photosKept.first
        return Button {
            opened = chapter.id
        } label: {
            HStack(spacing: 10) {
                OwnerPhotoPicture(libraryID: first?.libraryID, shared: first.map { (photo: FriendChapter.Photo) in (photo.id, chapter.id) })
                    .frame(width: 32, height: 32)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(chapter.name).foregroundStyle(Paper.ink).lineLimit(1)
                    Text(OwnerChapterText.summary(of: chapter)).font(.caption).foregroundStyle(Paper.muted)
                    if let line = OwnerChapterText.missing(chapter) { PaperStatus(.info, line).font(.caption) }
                    ForEach(OwnerChapterText.waiting(in: chapter), id: \.self) { (line: String) in
                        PaperStatus(.waiting, line).font(.caption)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").foregroundStyle(Paper.muted).accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("owner-chapters.\(chapter.id)")
        .sheet(isPresented: Binding<Bool>(
            get: { opened == chapter.id },
            set: { (shown: Bool) -> Void in if !shown { opened = nil } }
        )) { OwnerChapterSheet(chapterID: chapter.libraryChapterID ?? "", sharedID: chapter.id) }
    }
}
