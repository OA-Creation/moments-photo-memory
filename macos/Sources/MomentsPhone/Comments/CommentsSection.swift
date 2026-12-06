import MomentsCore
import SwiftUI

/// The replies under a photo's memories (mock-ups B2 and P3, built in
/// package U4), shown inside the photo page. Placeholder until U4, which
/// adds the replies to the shelf's photos through shared code.
struct CommentsSection: View {
    let photoID: String

    var body: some View {
        Section {
            EmptyView()
        }
        .accessibilityIdentifier("comments")
    }
}
