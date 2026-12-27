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
        /// Asks again once the chapter was read or is online again.
        let state: FriendChapter.State?
    }

    var body: some View {
        let image: CGImage? = loaded?.photoID == photoID ? loaded?.image : nil
        Group {
            if fills {
                Paper.well
                    .overlay { if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() } }
                    .overlay { if image == nil, missingID == photoID { missing } }
                    .clipped()
            } else if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else if missingID == photoID {
                missing
            } else {
                WaitingIndicator()
            }
        }
        .task(id: Request(photoID: photoID, state: friends?.chapters.first { $0.id == chapterID }?.state)) {
            guard loaded?.photoID != photoID else { return }
            let id: String = photoID
            let size: Int = maxPixelSize
            let data: Data? = await friends?.picture(of: id, in: chapterID)
            let picture: CGImage? = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                data.flatMap { ImageDecoding.propertiesAndThumbnail(from: $0, maxPixelSize: size)?.thumbnail }
            }.value
            guard !Task.isCancelled else { return }
            if let picture { loaded = (id, picture) }
            missingID = picture == nil ? id : nil
        }
    }

    private var missing: some View {
        Image(systemName: "photo").foregroundStyle(Paper.muted).accessibilityHidden(true)
    }
}
