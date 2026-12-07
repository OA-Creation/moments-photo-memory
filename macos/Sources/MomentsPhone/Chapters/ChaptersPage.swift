import MomentsCore
import SwiftUI

/// The Chapters tab: every shared chapter, newest first (mock-up A3, built
/// in package U1). Its data is the shelf's cards (`ChapterShelf`), built
/// from the photo replica by shared code; how iCloud stands decides what
/// shows besides them (`PhoneStatus`). This page only lays them out.
/// Placeholder until U1: the chapter names, each opening its reading page.
struct ChaptersPage: View {
    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneStatus.self) private var status

    var body: some View {
        let state: ChaptersShelfState = status.shelf(hasChapters: shelf.mayHoldChapters)
        Group {
            if state == .noSharedChapters {
                NoSharedChaptersView()
            } else {
                List(shelf.cards) { (card: ChapterCard) in
                    NavigationLink(value: PhoneRoute.chapter(card.id)) {
                        Text(card.name)
                    }
                    .accessibilityIdentifier("chapters.card")
                }
                .safeAreaInset(edge: .top) {
                    if state == .joining { JoiningBanner() }
                }
            }
        }
        .navigationTitle("Chapters")
    }
}
