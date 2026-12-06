import MomentsCore
import SwiftUI

/// One photo with its memories, where this person writes theirs (mock-ups
/// B1 to B6, built in package U3). A notification about a memory opens
/// here with `memoryID` set. The photo and its memories come from the
/// shelf (`ChapterShelf.photo(id:)`); writing goes through the shared
/// memory service. Placeholder until U3: the memories' words, then the
/// replies.
struct WritingPage: View {
    let photoID: String
    let memoryID: String?
    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneStatus.self) private var status

    var body: some View {
        let photo: TimelineItemSnapshot? = shelf.photo(id: photoID)
        List {
            ForEach(photo?.memories ?? []) { (memory: TimelineMemorySnippet) in
                VStack(alignment: .leading) {
                    Text(memory.text)
                    if status.unsentMemoryIDs.contains(memory.memoryID) {
                        Label("Not synced yet", systemImage: "icloud.slash")
                    }
                }
                .accessibilityIdentifier(memory.memoryID == memoryID ? "writing.memory.opened" : "writing.memory")
            }
            CommentsSection(photoID: photoID)
        }
        .navigationTitle(photo?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
    }
}
