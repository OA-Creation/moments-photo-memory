import MomentsCore
import SwiftUI

extension EnvironmentValues {
    /// The app's chapters shared with friends. Nil, or `isEnabled` false: the
    /// pages show nothing of them.
    @Entry var chapterFriends: (any ChapterFriends)?
}

/// Where both apps' windows get their ``ChapterFriends`` from.
@MainActor
enum ChapterFriendsSource {
    /// Nil until the one that talks to iCloud is put in here.
    static let current: (any ChapterFriends)? = {
        #if DEBUG
        return ChapterFriendsDemo.requested()
        #else
        return nil
        #endif
    }()
}

/// A photo of a shared chapter. Its picture is asked for each time and held
/// only while it shows: it must be gone from everywhere once the chapter is.
struct SharedChapterPicture: View {
    let photoID: String
    let chapterID: FriendChapter.ID
    /// Fills the frame it is given, or shows the whole photo in it.
    var fills = true
    var maxPixelSize = 1_200

    @Environment(\.chapterFriends) private var friends
    @State private var loaded: (photoID: String, image: CGImage)?
    @State private var missingID: String?

    private struct Request: Equatable {
        let photoID: String
        let chapterID: FriendChapter.ID
        /// Asks again once the chapter was read or is online again.
        let state: FriendChapter.State?
        let isThere: Bool
    }

    /// Whether the chapter still has the photo: the picture goes with it.
    private var isThere: Bool {
        guard let friends, friends.isEnabled else { return false }
        return friends.chapters.first { $0.id == chapterID }?.photos.contains { $0.id == photoID } == true
    }

    var body: some View {
        let isThere: Bool = isThere
        let state: FriendChapter.State? = friends?.chapters.first { $0.id == chapterID }?.state
        let image: CGImage? = isThere && loaded?.photoID == photoID ? loaded?.image : nil
        Group {
            if fills {
                Paper.well
                    .overlay {
                        if let image { Image(decorative: image, scale: 1).resizable().scaledToFill().allowsHitTesting(false) }
                    }
                    .overlay { if image == nil, missingID == photoID { missing } }
                    .clipped()
            } else if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else if missingID == photoID || !isThere {
                missing
            } else {
                WaitingIndicator()
            }
        }
        .task(id: Request(photoID: photoID, chapterID: chapterID, state: state, isThere: isThere)) { await load() }
    }

    private func load() async {
        guard isThere else {
            loaded = nil
            return
        }
        guard loaded?.photoID != photoID else { return }
        loaded = nil
        let id: String = photoID
        let size: Int = maxPixelSize
        // A picture that can't be had now is asked for a few times more.
        for pause in [5, 20, 60, 0] {
            let data: Data? = await friends?.picture(of: id, in: chapterID)
            let picture: CGImage? = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                data.flatMap { ImageDecoding.propertiesAndThumbnail(from: $0, maxPixelSize: size)?.thumbnail }
            }.value
            guard !Task.isCancelled, isThere else { return }
            if let picture {
                loaded = (id, picture)
                missingID = nil
                return
            }
            missingID = id
            guard pause > 0, (try? await Task.sleep(for: .seconds(pause))) != nil else { return }
        }
    }

    private var missing: some View {
        Image(systemName: "photo").foregroundStyle(Paper.muted).accessibilityHidden(true)
    }
}
