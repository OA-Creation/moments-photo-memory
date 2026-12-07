import MomentsCore
import SwiftUI

/// One chapter to read: its days, places, photos and both people's words
/// (mock-up A4, built in package U2). The chapter comes built from the
/// shelf (`ChapterShelf.chapter(id:)`). Placeholder until U2: the chapter's
/// photos in order, each opening its photo page.
struct ChapterReadPage: View {
    let chapterID: String
    @Environment(ChapterShelf.self) private var shelf

    var body: some View {
        let chapter: TimelineTrip? = shelf.chapter(id: chapterID)
        List(chapter?.orderedItems ?? []) { (photo: TimelineItemSnapshot) in
            NavigationLink(value: PhoneRoute.photo(photo.id, memoryID: nil)) {
                Text(photo.title)
            }
            .accessibilityIdentifier("chapter.photo")
        }
        .navigationTitle(chapter?.name ?? "")
    }
}
