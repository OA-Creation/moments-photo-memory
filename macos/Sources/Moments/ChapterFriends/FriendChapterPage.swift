import MomentsCore
import SwiftUI

/// A chapter shared with friends, as everybody in it reads it, its owner too.
/// Only its name yet, and nothing opens it: the page itself comes next.
struct FriendChapterPage: View {
    let chapterID: FriendChapter.ID

    @Environment(\.chapterFriends) private var friends

    var body: some View {
        if let friends, friends.isEnabled, let chapter = friends.chapters.first(where: { $0.id == chapterID }) {
            Text(verbatim: chapter.name).font(PaperType.title).foregroundStyle(Paper.ink)
        }
    }
}
