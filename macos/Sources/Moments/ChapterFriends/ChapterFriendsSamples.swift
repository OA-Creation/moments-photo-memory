#if DEBUG
import Foundation
import MomentsCore

/// What `ChapterFriendsDemo` holds, over the demo library: `journeyB` is
/// shared, `journeyA` can be. Every name is made up.
@MainActor
enum ChapterFriendsSamples {
    static let chapters: [FriendChapter] = [mine, InMemoryChapterFriends.fromAFriend]

    private static func ids(_ numbers: ClosedRange<Int>) -> [String] {
        numbers.map { (number: Int) -> String in String(format: "D%04d", number) }
    }

    static let offers: [String: ChapterOffer] = [
        "journeyA": ChapterOffer(
            name: "Autumn by the river", photoIDs: ids(1...6),
            photoWords: ["D0002": [ChapterOffer.Text(id: "sample-photo-words", text: "The first cold morning.")]],
            chapterWords: [ChapterOffer.Text(id: "sample-chapter-words", text: "We walked until the lights came on.")],
            leftOut: [.othersPhotos: 8, .othersWords: 3, .sealedWords: 1]
        ),
        "journeyB": ChapterOffer(
            name: "Weekend hike", photoIDs: ids(15...22),
            photoWords: ["D0020": [ChapterOffer.Text(id: "sample-hike-words", text: "Nobody wanted to go back.")]],
            chapterWords: [], leftOut: [:]
        )
    ]

    private static let mine: FriendChapter = {
        var chapter: FriendChapter = InMemoryChapterFriends.mine
        chapter.role = .owner(chapterID: "journeyB")
        for (index, id) in ids(15...19).enumerated() where chapter.photos.indices.contains(index) {
            chapter.photos[index].libraryID = id
        }
        return chapter
    }()
}
#endif
